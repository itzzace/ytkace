#import <Foundation/Foundation.h>

// YouTube-only volume, 1.0 = 100%. Doesn't touch the phone's volume.
double YTKACEYouTubeVolume(void);
double YTKACEYouTubeVolumeMax(void);
void YTKACESetYouTubeVolume(double level);
void YTKACEInstallYouTubeVolumeHooks(void);
