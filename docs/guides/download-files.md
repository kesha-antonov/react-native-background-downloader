# Download a file in React Native and Expo

Updated 28.12.2026. Checked with expo-file-system 58, react-native-blob-util 1.2.0 and version 5.3.1 of this library.

For a file of a few megabytes in an Expo app, use `File.downloadFileAsync` from `expo-file-system`: one call saves the file to disk. Use `fetch` when you need the contents and not a file. Take a background downloader when the file is large and the download has to go on after the user leaves the app, on Android as well as on iOS, and to be found again after a restart.

| You need | Take |
|---|---|
| JSON, text, a small picture in memory | `fetch` |
| A file on disk while the app is open | `File.downloadFileAsync` |
| The same with progress, pause and cancel | `File.createDownloadTask` |
| A large file that goes on in the background on iOS and Android and survives a restart | A background downloader, such as this library |

## 1. fetch, when you need the contents

`fetch` puts the whole answer in memory. That is right for data and wrong for a video.

```ts
export async function loadCatalog(url: string): Promise<unknown> {
  const response = await fetch(url)
  if (!response.ok) throw new Error(`The server answered ${response.status}`)
  return response.json()
}
```

Check `response.ok`: `fetch` does not throw on a 404 or a 500.

## 2. expo-file-system, for a file while the app is open

```bash
npx expo install expo-file-system
```

One call, no progress:

```ts
import { File, Paths } from 'expo-file-system'

export async function downloadInvoice(url: string) {
  const target = new File(Paths.document, 'invoice.pdf')
  // idempotent: replace the file when it is already there
  const file = await File.downloadFileAsync(url, target, { idempotent: true })
  return file.uri
}
```

`Paths.document` keeps the file until the app deletes it, `Paths.cache` is for what the system may remove. A status outside 2xx rejects. If a download breaks on Android, a part of the file may stay at the destination, on iOS nothing is left, so download to a temporary name when a half file could be opened by mistake.

With progress, pause and cancel:

```ts
import { File, Paths } from 'expo-file-system'

export function videoDownload(url: string, onPercent: (percent: number) => void) {
  return File.createDownloadTask(url, new File(Paths.document, 'video.mp4'), {
    onProgress: ({ bytesWritten, totalBytes }) => {
      // -1 when the server sends no Content-Length
      if (totalBytes > 0) onPercent(Math.round((bytesWritten / totalBytes) * 100))
    },
  })
}

// const task = videoDownload(url, setPercent)
// const file = await task.downloadAsync()   null when it was paused
// await task.pauseAsync()
// await task.resumeAsync()
```

What it does not do, from the [Expo docs](https://docs.expo.dev/versions/latest/sdk/filesystem/): `sessionType: 'background'` is for iOS, Android accepts the option and ignores it. And the JavaScript task is not restored if the app is terminated or relaunched, so its promise and progress live only as long as the app does.

## 3. In the background, on both platforms

The system can download for you: a background `URLSession` on iOS, `DownloadManager` or a data transfer job on Android. This library puts them behind one API and keeps the list of downloads across restarts.

```bash
npx expo install @kesha-antonov/react-native-background-downloader
```

It has native code, so it needs a development build and does not run in Expo Go. The config plugin and the bare React Native steps are in [Installation](https://kesha-antonov.com/react-native-background-downloader/installation).

Start a download:

```ts
import { completeHandler, createDownloadTask, directories } from '@kesha-antonov/react-native-background-downloader'

export function downloadEpisode(id: string, url: string, onPercent: (percent: number) => void) {
  const task = createDownloadTask({
    id,
    url,
    destination: `${directories.documents}/${id}.mp3`,
    metadata: { url },
  })
    .progress(({ bytesDownloaded, bytesTotal }) => {
      if (bytesTotal > 0) onPercent(Math.round((bytesDownloaded / bytesTotal) * 100))
    })
    .done(() => completeHandler(id))
    .error(({ error, errorCode }) => {
      console.warn(id, errorCode, error)
      completeHandler(id)
    })

  task.start()
  return task
}
```

`completeHandler` tells the system that the app has dealt with the result. Call it after both an end and an error.

Find the downloads again when the app starts. This is the part that makes a background download useful, and the part that is easy to forget:

```ts
import { completeHandler, getExistingDownloadTasks } from '@kesha-antonov/react-native-background-downloader'

export async function restoreDownloads(onReady: (id: string) => void) {
  for (const task of await getExistingDownloadTasks()) {
    // It ended while the app was not running, so its done handler is not called
    if (task.state === 'DONE') {
      onReady(task.id)
      completeHandler(task.id)
      continue
    }
    task
      .done(() => {
        onReady(task.id)
        completeHandler(task.id)
      })
      .error(() => completeHandler(task.id))
  }
}
```

`task.pause()`, `task.resume()` and `task.stop()` work on both platforms. To resume from the same place the server has to support range requests.

## What the background does not promise

- **A force quit on iOS stops everything.** If the user swipes the app away in the App Switcher, [the system cancels its background transfers](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)). No library can change that
- **The system chooses the pace.** Apple says that transfers started while the app is in the background always run [at the discretion of the system](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/isdiscretionary), for example later, on Wi-Fi and power. Start large downloads while the app is open
- **Android 14 and later ask for a notification** for a [user-initiated data transfer job](https://developer.android.com/develop/background-work/background-tasks/uidt), and it can be scheduled only while the app is visible. The library falls back to other ways when it is not: see [Platform notes](https://kesha-antonov.com/react-native-background-downloader/platform-notes)

## Other libraries

`react-native-blob-util` 1.x also has [downloads that outlive the app](https://github.com/RonRadtke/react-native-blob-util/blob/master/docs/downloads.md) on iOS and Android, found again with `background.list()`. Its background downloads cannot be paused, and it has a full file system API, which this library does not. `react-native-fs` has background downloads on iOS only, and its last release is from 2022. The full table is in [Comparison](https://kesha-antonov.com/react-native-background-downloader/comparison).

## Questions

### How do I save a downloaded file to Photos or Downloads?

Download it into the app's own folder first, then hand it over: `expo-media-library` for photos and videos, `expo-sharing` for the system share sheet, where the user picks the place.

### Why does the progress show a wrong percent or none?

The server did not send `Content-Length`, often because it compresses the answer or builds it on the fly. Show the number of downloaded bytes instead of a percent.

### How do I download a file behind a login?

Pass the token in `headers`: all three ways take them. For a long background download a signed URL is safer than a token that may end before the file does.

### Do I need a background downloader for a 5 MB PDF?

No. If starting again from zero costs the user a few seconds, `expo-file-system` is enough and is one dependency less.
