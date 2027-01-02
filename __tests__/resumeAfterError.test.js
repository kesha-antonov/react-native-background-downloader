import { NativeModules, Platform } from 'react-native'
import { createDownloadTask } from '../src/index'

const emit = (name, data) => global.__RNBackgroundDownloaderEmitEvent(name, data)

const startDownload = (id, onError = jest.fn()) => {
  const onDone = jest.fn()
  const task = createDownloadTask({ id, url: 'https://example.com/file.zip', destination: '/tmp/file.zip' })
    .done(onDone)
    .error(onError)
  task.start()
  return { task, onDone }
}

const fail = (id) => emit('downloadFailed', { id, error: 'HTTP error: 503', errorCode: 503 })
const complete = (id) => emit('downloadComplete', { id, location: '/tmp/file.zip', bytesDownloaded: 10, bytesTotal: 10 })

describe('a task used again after an error', () => {
  test('gets events when it is resumed later', async () => {
    const { task, onDone } = startDownload('resume-later')
    fail('resume-later')

    await task.resume()
    complete('resume-later')

    expect(onDone).toHaveBeenCalledTimes(1)
    expect(task.state).toBe('DONE')
  })

  test('gets events when it is resumed in the error handler', () => {
    const { task, onDone } = startDownload('resume-in-handler', () => { task.resume() })
    fail('resume-in-handler')

    complete('resume-in-handler')

    expect(onDone).toHaveBeenCalledTimes(1)
  })

  test('a new task with the same id created in the error handler gets events', () => {
    let retry
    startDownload('retry-in-handler', () => { retry = startDownload('retry-in-handler') })
    fail('retry-in-handler')

    complete('retry-in-handler')

    expect(retry.onDone).toHaveBeenCalledTimes(1)
  })

  test.each(['ios', 'android'])('takes new headers on %s', async (os) => {
    const platform = Platform.OS
    const updateTaskHeaders = jest.fn().mockResolvedValue(true)
    NativeModules.RNBackgroundDownloader.updateTaskHeaders = updateTaskHeaders
    try {
      Platform.OS = os
      const { task } = startDownload('new-headers')
      fail('new-headers')

      await task.setDownloadParams({ ...task.downloadParams, headers: { Authorization: 'new' } })

      expect(updateTaskHeaders).toHaveBeenCalledWith('new-headers', { Authorization: 'new' })
    } finally {
      Platform.OS = platform
      delete NativeModules.RNBackgroundDownloader.updateTaskHeaders
    }
  })
})
