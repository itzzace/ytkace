// TV discovery for sideloaded installs.
//
// YouTube finds DIAL TVs (Fire TV, smart TVs) by multicasting an SSDP M-SEARCH to
// 239.255.255.250:1900. iOS only allows multicast with Apple's restricted
// com.apple.developer.networking.multicast entitlement, which re-signing drops, so
// the send fails with EHOSTUNREACH and no TV ever shows up. Unicast only needs Local
// Network access, so when the multicast send fails the same M-SEARCH goes to every
// address on the local /24 instead. Some TVs (Fire TV) only answer multicast, so the
// network is also probed for DIAL device descriptions over plain HTTP, and each TV
// found is handed to YouTube as the SSDP reply it would have sent.
#import "../Downloads/DownloadLog.h"

#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <errno.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <fcntl.h>
#import <poll.h>
#import <unistd.h>
#import <sys/resource.h>

typedef struct __SecTask *YTKACESecTaskRef;
extern "C" YTKACESecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern "C" CFTypeRef SecTaskCopyValueForEntitlement(YTKACESecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static NSString *YTKACECastAddress(const struct sockaddr *address) {
    if (address == NULL || address->sa_family != AF_INET) return @"?";
    const struct sockaddr_in *in = (const struct sockaddr_in *)address;
    char text[INET_ADDRSTRLEN] = {0};
    inet_ntop(AF_INET, &in->sin_addr, text, sizeof(text));
    return [NSString stringWithFormat:@"%s:%u", text, ntohs(in->sin_port)];
}

static BOOL YTKACEIsSSDPMulticast(const struct sockaddr *address) {
    if (address == NULL || address->sa_family != AF_INET) return NO;
    const struct sockaddr_in *in = (const struct sockaddr_in *)address;
    return ntohs(in->sin_port) == 1900 && in->sin_addr.s_addr == inet_addr("239.255.255.250");
}

static BOOL YTKACEIsSSDP(const struct sockaddr *address) {
    return address != NULL && address->sa_family == AF_INET &&
        ntohs(((const struct sockaddr_in *)address)->sin_port) == 1900;
}

// The Wi-Fi address and netmask (en0, else the first active non-loopback IPv4).
static BOOL YTKACELocalNetwork(in_addr_t *address, in_addr_t *mask) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    BOOL found = NO;
    for (int pass = 0; pass < 2 && !found; pass++) {
        for (struct ifaddrs *item = list; item != NULL; item = item->ifa_next) {
            if (item->ifa_addr == NULL || item->ifa_addr->sa_family != AF_INET || item->ifa_netmask == NULL) continue;
            if (!(item->ifa_flags & IFF_UP) || (item->ifa_flags & IFF_LOOPBACK)) continue;
            if (pass == 0 && strcmp(item->ifa_name, "en0") != 0) continue;
            *address = ((struct sockaddr_in *)item->ifa_addr)->sin_addr.s_addr;
            *mask = ((struct sockaddr_in *)item->ifa_netmask)->sin_addr.s_addr;
            found = YES;
            break;
        }
    }
    freeifaddrs(list);
    return found;
}

// Sends the M-SEARCH to every host on the local network (at most a /24).
static NSUInteger YTKACEUnicastSearch(int fd, const void *buffer, size_t length, int flags) {
    in_addr_t local = 0, mask = 0;
    if (!YTKACELocalNetwork(&local, &mask)) return 0;
    uint32_t hostLocal = ntohl(local);
    uint32_t hostMask = ntohl(mask) | 0xFFFFFF00u; // never sweep more than 254 hosts
    uint32_t network = hostLocal & hostMask;
    uint32_t broadcast = network | ~hostMask;
    NSUInteger sent = 0;
    for (uint32_t host = network + 1; host < broadcast; host++) {
        struct sockaddr_in target = {};
        target.sin_len = sizeof(target);
        target.sin_family = AF_INET;
        target.sin_port = htons(1900);
        target.sin_addr.s_addr = htonl(host);
        if (sendto(fd, buffer, length, flags, (const struct sockaddr *)&target, sizeof(target)) >= 0) sent++;
    }
    return sent;
}

#pragma mark - Probe

// Ports and paths TVs serve their DIAL device description on.
static NSArray<NSArray *> *YTKACEDialEndpoints(void) {
    return @[
        @[@60000, @[@"/dd.xml"]],                                   // Fire TV, Amazon
        @[@8008, @[@"/ssdp/device-desc.xml", @"/dd.xml"]],          // Android/Google TV
        @[@8060, @[@"/dial/dd.xml"]],                               // Roku
    ];
}

static dispatch_queue_t YTKACECastQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ytkace.cast", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSMutableDictionary<NSString *, NSString *> *YTKACEDialDevices; // location -> USN, cast queue only
static NSMutableDictionary<NSString *, NSDate *> *YTKACEDialSeen;      // location -> last probe that found it
static NSDate *YTKACELastProbe;
static NSString * const YTKACEKnownTVsKey = @"YTKACE.Cast.KnownTVs";

// TVs found before are remembered per network so they show up right away next launch;
// YouTube still fetches each one's description, so a TV that's off isn't listed.
static NSString *YTKACENetworkKey(void) {
    in_addr_t local = 0, mask = 0;
    if (!YTKACELocalNetwork(&local, &mask)) return nil;
    struct in_addr network = {local & mask};
    return [NSString stringWithFormat:@"%s/%08x", inet_ntoa(network), ntohl(mask)];
}

static void YTKACESaveKnownTVs(void) {
    NSString *network = YTKACENetworkKey();
    if (network == nil) return;
    NSMutableDictionary *all = [[NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEKnownTVsKey] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    all[network] = [YTKACEDialDevices copy];
    [NSUserDefaults.standardUserDefaults setObject:all forKey:YTKACEKnownTVsKey];
}

static void YTKACELoadKnownTVs(void) {
    static BOOL loaded;
    if (loaded) return;
    loaded = YES;
    NSString *network = YTKACENetworkKey();
    NSDictionary *saved = network != nil
        ? [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEKnownTVsKey][network] : nil;
    if (![saved isKindOfClass:NSDictionary.class]) return;
    NSDate *now = NSDate.date;
    [saved enumerateKeysAndObjectsUsingBlock:^(id location, id udn, __unused BOOL *stop) {
        if (![location isKindOfClass:NSString.class] || ![udn isKindOfClass:NSString.class]) return;
        YTKACEDialDevices[location] = udn;
        YTKACEDialSeen[location] = now;
    }];
    YTKACEDebugLog(@"cast", @"loaded %lu known TVs for %@", (unsigned long)saved.count, network);
}
static BOOL YTKACEProbing;

// Hosts in the local /24 with any of the given ports open.
static NSArray<NSArray *> *YTKACEOpenPorts(in_addr_t local, in_addr_t mask) {
    uint32_t hostMask = ntohl(mask) | 0xFFFFFF00u;
    uint32_t network = ntohl(local) & hostMask;
    uint32_t broadcast = network | ~hostMask;
    NSMutableArray *targets = [NSMutableArray array];
    for (uint32_t host = network + 1; host < broadcast; host++) {
        for (NSArray *endpoint in YTKACEDialEndpoints()) [targets addObject:@[@(host), endpoint[0]]];
    }
    NSMutableArray *open = [NSMutableArray array];
    // Phones on Wi-Fi can take over a second to answer, and most addresses never do,
    // so many connects run at once (raising the open-file limit if it's low).
    struct rlimit limit = {};
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur < 2048) {
        limit.rlim_cur = MIN((rlim_t)2048, limit.rlim_max);
        setrlimit(RLIMIT_NOFILE, &limit);
        getrlimit(RLIMIT_NOFILE, &limit);
    }
    const NSUInteger batch = (NSUInteger)MAX(32, MIN((long)targets.count, (long)limit.rlim_cur - 256));
    struct pollfd *fds = (struct pollfd *)calloc(batch, sizeof(struct pollfd));
    if (fds == NULL) return @[];
    for (NSUInteger start = 0; start < targets.count; start += batch) {
        NSUInteger count = MIN(batch, targets.count - start);
        NSUInteger used = 0;
        for (NSUInteger i = 0; i < count; i++) {
            NSArray *target = targets[start + i];
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) continue;
            fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
            int on = 1;
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
            struct sockaddr_in address = {};
            address.sin_len = sizeof(address);
            address.sin_family = AF_INET;
            address.sin_port = htons([target[1] unsignedShortValue]);
            address.sin_addr.s_addr = htonl([target[0] unsignedIntValue]);
            connect(fd, (struct sockaddr *)&address, sizeof(address));
            fds[used].fd = fd;
            fds[used].events = POLLOUT;
            fds[used].revents = 0;
            used++;
        }
        // Wait up to 1.5s for this batch, then collect the sockets that connected.
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.5];
        NSMutableSet *done = [NSMutableSet set];
        while (done.count < used) {
            int remaining = (int)MAX(0.0, deadline.timeIntervalSinceNow * 1000.0);
            if (remaining == 0 || poll(fds, (nfds_t)used, remaining) <= 0) break;
            for (NSUInteger i = 0; i < used; i++) {
                if (fds[i].revents == 0 || [done containsObject:@(i)]) continue;
                [done addObject:@(i)];
                int error = 0;
                socklen_t size = sizeof(error);
                getsockopt(fds[i].fd, SOL_SOCKET, SO_ERROR, &error, &size);
                if (error == 0 && (fds[i].revents & POLLOUT)) [open addObject:targets[start + i]];
                fds[i].events = 0;
            }
        }
        for (NSUInteger i = 0; i < used; i++) close(fds[i].fd);
    }
    free(fds);
    return open;
}

// Fetches a DIAL device description; returns its UDN when it is one.
static NSString *YTKACEDialUDN(NSURL *location) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:location];
    request.timeoutInterval = 2.0;
    __block NSString *udn = nil;
    dispatch_semaphore_t wait = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, __unused NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        NSString *body = data.length != 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        BOOL dial = [http valueForHTTPHeaderField:@"Application-URL"].length != 0 ||
            [body containsString:@"dial-multiscreen-org"];
        if (http.statusCode == 200 && dial) {
            NSRange open = [body rangeOfString:@"<UDN>"];
            NSRange close = [body rangeOfString:@"</UDN>"];
            if (open.location != NSNotFound && close.location != NSNotFound && close.location > NSMaxRange(open)) {
                udn = [body substringWithRange:NSMakeRange(NSMaxRange(open), close.location - NSMaxRange(open))];
            } else {
                udn = [NSString stringWithFormat:@"uuid:%@", NSUUID.UUID.UUIDString];
            }
        }
        dispatch_semaphore_signal(wait);
    }] resume];
    dispatch_semaphore_wait(wait, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    return udn;
}

// Hands every known TV to YouTube's discovery socket as an SSDP reply.
static void YTKACEInjectReplies(uint16_t port) {
    if (port == 0 || YTKACEDialDevices.count == 0) return;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return;
    struct sockaddr_in target = {};
    target.sin_len = sizeof(target);
    target.sin_family = AF_INET;
    target.sin_port = htons(port);
    target.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    [YTKACEDialDevices enumerateKeysAndObjectsUsingBlock:^(NSString *location, NSString *udn, __unused BOOL *stop) {
        NSString *reply = [NSString stringWithFormat:
            @"HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\nLOCATION: %@\r\n"
             "SERVER: Linux UPnP/1.0 DIAL/1.0\r\nST: urn:dial-multiscreen-org:service:dial:1\r\n"
             "USN: %@::urn:dial-multiscreen-org:service:dial:1\r\n\r\n", location, udn];
        NSData *bytes = [reply dataUsingEncoding:NSUTF8StringEncoding];
        sendto(fd, bytes.bytes, bytes.length, 0, (struct sockaddr *)&target, sizeof(target));
        usleep(15000); // YouTube reads one reply at a time; a burst can overflow its buffer
    }];
    close(fd);
}

static void YTKACEProbeNetwork(uint16_t port) {
    dispatch_async(YTKACECastQueue(), ^{
        if (YTKACEDialDevices == nil) YTKACEDialDevices = [NSMutableDictionary dictionary];
        if (YTKACEDialSeen == nil) YTKACEDialSeen = [NSMutableDictionary dictionary];
        YTKACELoadKnownTVs();
        YTKACEInjectReplies(port);
        if (YTKACEProbing || (YTKACELastProbe != nil && -YTKACELastProbe.timeIntervalSinceNow < 30.0)) return;
        YTKACEProbing = YES;
        YTKACELastProbe = NSDate.date;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            in_addr_t local = 0, mask = 0;
            NSMutableDictionary *found = [NSMutableDictionary dictionary];
            NSDate *start = NSDate.date;
            if (YTKACELocalNetwork(&local, &mask)) {
                dispatch_group_t group = dispatch_group_create();
                NSObject *lock = [NSObject new];
                for (NSArray *open in YTKACEOpenPorts(local, mask)) {
                    struct in_addr address = {htonl([open[0] unsignedIntValue])};
                    NSString *host = [NSString stringWithUTF8String:inet_ntoa(address)];
                    for (NSArray *endpoint in YTKACEDialEndpoints()) {
                        if (![endpoint[0] isEqual:open[1]]) continue;
                        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            for (NSString *path in endpoint[1]) {
                                NSString *text = [NSString stringWithFormat:@"http://%@:%@%@", host, open[1], path];
                                NSString *udn = YTKACEDialUDN([NSURL URLWithString:text]);
                                if (udn.length == 0) continue;
                                @synchronized (lock) { found[text] = udn; }
                                break;
                            }
                        });
                    }
                }
                dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC));
            }
            YTKACEDebugLog(@"cast", @"probe found %lu TVs in %.1fs: %@", (unsigned long)found.count,
                           -start.timeIntervalSinceNow, [found.allKeys componentsJoinedByString:@" "]);
            dispatch_async(YTKACECastQueue(), ^{
                // A TV can miss one probe (asleep, slow Wi-Fi); keep it until it has been
                // missing for 10 minutes.
                NSDate *now = NSDate.date;
                [found enumerateKeysAndObjectsUsingBlock:^(NSString *location, NSString *udn, __unused BOOL *stop) {
                    YTKACEDialDevices[location] = udn;
                    YTKACEDialSeen[location] = now;
                }];
                for (NSString *location in YTKACEDialSeen.allKeys) {
                    if (-YTKACEDialSeen[location].timeIntervalSinceNow < 600.0) continue;
                    [YTKACEDialSeen removeObjectForKey:location];
                    [YTKACEDialDevices removeObjectForKey:location];
                }
                YTKACESaveKnownTVs();
                YTKACEProbing = NO;
                YTKACEInjectReplies(port);
            });
        });
    });
}

static uint16_t YTKACESocketPort(int fd) {
    struct sockaddr_in address = {};
    socklen_t size = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &size) != 0 || address.sin_family != AF_INET) return 0;
    return ntohs(address.sin_port);
}

static BOOL YTKACEForceUnicast(void) {
    static BOOL forced;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ forced = getenv("YTKACE_FORCE_SSDP_UNICAST") != NULL; });
    return forced;
}

static ssize_t YTKACECastSendto(int fd, const void *buffer, size_t length, int flags,
                                const struct sockaddr *address, socklen_t addressLength) {
    if (!YTKACEIsSSDPMulticast(address)) {
        ssize_t result = sendto(fd, buffer, length, flags, address, addressLength);
        if (YTKACEIsSSDP(address)) {
            YTKACEDebugLog(@"cast", @"SSDP send to %@ -> %ld", YTKACECastAddress(address), (long)result);
        }
        return result;
    }
    ssize_t result = YTKACEForceUnicast() ? -1 : sendto(fd, buffer, length, flags, address, addressLength);
    int error = YTKACEForceUnicast() ? EHOSTUNREACH : errno;
    if (result >= 0 || (error != EHOSTUNREACH && error != EPERM && error != ENETUNREACH)) {
        YTKACEDebugLog(@"cast", @"SSDP multicast -> %ld%@", (long)result,
                       result < 0 ? [NSString stringWithFormat:@" errno=%d (%s)", error, strerror(error)] : @"");
        if (result < 0) errno = error;
        return result;
    }
    NSUInteger sent = YTKACEUnicastSearch(fd, buffer, length, flags);
    YTKACEDebugLog(@"cast", @"SSDP multicast blocked (errno=%d), sent to %lu hosts instead", error, (unsigned long)sent);
    YTKACEProbeNetwork(YTKACESocketPort(fd));
    if (sent == 0) {
        errno = error;
        return -1;
    }
    return (ssize_t)length;
}

static ssize_t YTKACECastRecvfrom(int fd, void *buffer, size_t length, int flags,
                                  struct sockaddr *address, socklen_t *addressLength) {
    ssize_t result = recvfrom(fd, buffer, length, flags, address, addressLength);
    if (result >= 15 && strncmp((const char *)buffer, "HTTP/1.1 200 OK", 15) == 0 &&
        memmem(buffer, (size_t)result, "LOCATION:", 9) != NULL) {
        NSString *text = [[NSString alloc] initWithBytes:buffer length:(NSUInteger)result encoding:NSUTF8StringEncoding];
        NSRange start = [text rangeOfString:@"LOCATION: " options:NSCaseInsensitiveSearch];
        NSString *location = start.location == NSNotFound ? @"?" :
            [[text substringFromIndex:NSMaxRange(start)] componentsSeparatedByString:@"\r\n"].firstObject;
        // Replies handed over by the probe arrive from loopback. YouTube treats every reply
        // from one address as the same device, so make each look like it came from its TV.
        struct sockaddr_in *in = (address != NULL && address->sa_family == AF_INET) ? (struct sockaddr_in *)address : NULL;
        if (in != NULL && in->sin_addr.s_addr == htonl(INADDR_LOOPBACK)) {
            NSString *host = [NSURL URLWithString:location].host;
            struct in_addr tv = {};
            if (host.length != 0 && inet_aton(host.UTF8String, &tv) != 0) {
                in->sin_addr = tv;
                in->sin_port = htons(1900);
            }
        }
        YTKACEDebugLog(@"cast", @"SSDP reply from %@: %@", YTKACECastAddress(address), location);
    }
    return result;
}

__attribute__((used)) static const struct { const void *replacement; const void *replacee; }
YTKACECastInterposes[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&YTKACECastSendto, (const void *)&sendto},
    {(const void *)&YTKACECastRecvfrom, (const void *)&recvfrom},
};

__attribute__((constructor)) static void YTKACECastDiscoveryInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        YTKACESecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
        id value = nil;
        if (task != NULL) {
            value = CFBridgingRelease(SecTaskCopyValueForEntitlement(
                task, CFSTR("com.apple.developer.networking.multicast"), NULL));
            CFRelease(task);
        }
        YTKACEDebugLog(@"cast", @"multicast entitlement = %@ (bundle %@)", value ?: @"MISSING",
                       NSBundle.mainBundle.bundleIdentifier);
    });
}
