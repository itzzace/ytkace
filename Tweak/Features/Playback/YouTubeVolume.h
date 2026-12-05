#import <Foundation/Foundation.h>

// YouTube-only volume, 1.0 = 100%. Doesn't touch the phone's volume.
double YTKACEYouTubeVolume(void);
double YTKACEYouTubeVolumeMax(void);
void YTKACESetYouTubeVolume(double level);
// A player the YouTube volume level must leave alone (the translated voice).
void YTKACEYouTubeVolumeIgnore(id player);
void YTKACEInstallYouTubeVolumeHooks(void);
