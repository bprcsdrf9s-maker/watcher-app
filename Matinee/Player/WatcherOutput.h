// mpv's output on iPhone, iPad and Mac, with two additions for Picture in Picture: the pictures it shows can be
// handed over as they come out of the decoder, and its Metal drawing can rest while the video plays on.

#ifndef WATCHER_OUTPUT_H
#define WATCHER_OUTPUT_H

#include <TargetConditionals.h>
#if TARGET_OS_IOS
#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct WatcherOutput WatcherOutput;

/// Gets each picture, on mpv's own drawing thread. It must not ask mpv anything there: mpv may be waiting for it.
typedef void (*WatcherPicture)(void *_Nullable context, CVPixelBufferRef _Nonnull picture);

/// For the mpv player that draws into `layer`, a CAMetalLayer. Made before mpv starts, freed after it's gone.
WatcherOutput *_Nonnull WatcherOutputCreate(const void *_Nonnull layer);
void WatcherOutputFree(WatcherOutput *_Nonnull output);

/// From now on `show` gets every picture; NULL ends that. Once this returns, the last one is no longer running.
void WatcherOutputFeed(WatcherOutput *_Nonnull output, WatcherPicture _Nullable show, void *_Nullable context);
/// Hands over the picture that's on now. False when there is none.
bool WatcherOutputShowNow(WatcherOutput *_Nonnull output, WatcherPicture _Nonnull show, void *_Nullable context);
/// Whether subtitles are drawn into the pictures handed over.
void WatcherOutputSetSubtitles(WatcherOutput *_Nonnull output, bool on);
/// Metal can't draw outside the app: while it rests, the video goes on without it.
void WatcherOutputRest(WatcherOutput *_Nonnull output, bool rest);
/// How many pictures Metal has started to draw.
int64_t WatcherOutputDrawn(WatcherOutput *_Nonnull output);

#endif
#endif
