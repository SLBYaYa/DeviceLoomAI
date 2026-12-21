# App events for DeviceLoomAI Performance

Use these optional helpers in a Debug build to time events the workbench cannot see from outside the process. Enable **Performance** and select the application before reproducing a scenario. Keep the device clock synchronized with the Mac. Events from before sampling or from a paused session are skipped.

## iOS Simulator

Add [DeviceLoomPerf.swift](DeviceLoomPerf.swift) to your Debug target. Wrap the calls below in the same conditional compilation check as the helper. Call `begin()` once on the main thread during startup. The helper listens to app lifecycle changes and records main run loop display-link intervals of 100 ms or longer. A long interval is a clue to investigate. It cannot count frames rendered by an independent video layer.

```swift
#if DEBUG && targetEnvironment(simulator)
DeviceLoomPerf.begin() // At startup
// In the first screen's presentation callback
DeviceLoomPerf.milestone("firstScreen")
// When the screen accepts input
DeviceLoomPerf.milestone("interactive")
#endif
```

## Android

Add [DeviceLoomPerf.java](DeviceLoomPerf.java) under `src/debug/java/example/performance`. Import `example.performance.DeviceLoomPerf` from your Debug source set. The workbench uses the debuggable app's own permissions to read its file. On builds without access, the process sampler continues with available metrics.

```java
DeviceLoomPerf.begin(this); // In Application.onCreate
// In the first screen's presentation callback
DeviceLoomPerf.milestone("firstScreen");
// When the screen accepts input
DeviceLoomPerf.milestone("interactive");
```

## Measuring playback and images

Use a monotonic clock to time the wait from requesting playback to the first frame actually displayed. Call `DeviceLoomPerf.record("videoFirstFrame", elapsedMilliseconds)` once per playback. Similarly, record the duration of each completed stall. Count cache hits and misses once per lookup. For thumbnails, divide the decoded pixel count by the displayed pixel count, accounting for screen scale. Do not send paths, IDs, URLs or playback content.

Applications can also append newline-delimited JSON to `Documents/DeviceLoomPerf.jsonl` in the simulator's data container or `files/DeviceLoomPerf.jsonl` on Android. Replace the example time with current Unix seconds. A numeric `seq` distinguishes identical events occurring within the same millisecond.

```json
{"event":"videoFirstFrame","time":1760000000.123,"value":457,"seq":1}
```

| Event | Numeric value |
| --- | --- |
| `firstScreen`, `interactive` | Milliseconds since the startup hook ran |
| `cold`, `warm`, `hot` | App-classified launch duration in ms, timestamped at completion |
| `frame`, `hang` | Frame interval or instrumented main-thread hang in ms |
| `background`, `foreground`, `pageExit` | 0 at the transition |
| `requestAfterExit` | Milliseconds after leaving a page that an associated request remained active |
| `videoFirstFrame`, `stall`, `releaseDelay` | Elapsed ms for playback start, a buffering stall or player release |
| `cacheHit`, `cacheMiss` | 1 per lookup |
| `preloadKiB`, `abandonedKiB` | KiB prefetched or discarded |
| `imagePixels`, `oversizedThumbnail` | Decoded pixel count or decoded-to-displayed area ratio |

The helpers rotate the local file at about 256 KiB. The workbench reads the latest 32 KiB, up to 256 lines per poll, and keeps up to 600 signals. Send discrete events, especially for frames. Bursts may be truncated. The diagnostics panel and reports show the latest readings, cache hit ratio and total observed stall time. The memory peak after a video starts includes all work in the process through the next page exit or player release event.
