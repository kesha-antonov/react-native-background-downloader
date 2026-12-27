/**
 * Downloads that finish while the app isn't running: iOS keeps them until JS has them,
 * and getExistingDownloadTasks() returns them as DONE.
 */
import { NativeModules, Platform } from 'react-native'
import { createDownloadTask, getExistingDownloadTasks } from '../src/index'

const emitEvent = global.__RNBackgroundDownloaderEmitEvent
const native = () => NativeModules.RNBackgroundDownloader

const finished = id => ({
  id,
  metadata: '{"title":"Episode 1"}',
  state: 3,
  bytesDownloaded: 10,
  bytesTotal: 10,
  errorCode: null,
})

const originalOS = Platform.OS

beforeEach(() => {
  Platform.OS = 'ios'
  native().stopTask.mockClear()
  native().stopTask.mockResolvedValue(undefined)
})

afterEach(() => {
  Platform.OS = originalOS
})

test('a completion for an id JS doesn\'t know yet is not acknowledged, so getExistingDownloadTasks still returns it', async () => {
  // After a relaunch, iOS delivers the completion before the app calls getExistingDownloadTasks
  emitEvent('downloadComplete', { id: 'not-claimed-yet', location: '/f', bytesDownloaded: 10, bytesTotal: 10 })

  expect(native().stopTask).not.toHaveBeenCalled()

  native().getExistingDownloadTasks.mockResolvedValueOnce([finished('not-claimed-yet')])
  const [task] = await getExistingDownloadTasks()

  expect(task.state).toBe('DONE')
  expect(task.metadata).toEqual({ title: 'Episode 1' })
  expect(native().stopTask).toHaveBeenCalledWith('not-claimed-yet')
})

test('a delivered completion is acknowledged before the done handler runs', () => {
  let stopCallsWhenHandled = -1
  createDownloadTask({ id: 'acked', url: 'https://example.com/f', destination: '/tmp/f' })
    .done(() => { stopCallsWhenHandled = native().stopTask.mock.calls.length })
    .start()

  emitEvent('downloadComplete', { id: 'acked', location: '/tmp/f', bytesDownloaded: 1, bytesTotal: 1 })

  expect(native().stopTask).toHaveBeenCalledWith('acked')
  // Sent first: a download the done handler starts with the same id must not be stopped
  expect(stopCallsWhenHandled).toBe(1)
})

test('nothing is acknowledged on Android, which hands a finished download over once by itself', async () => {
  Platform.OS = 'android'
  createDownloadTask({ id: 'android-done', url: 'https://example.com/f', destination: '/tmp/f' }).start()
  emitEvent('downloadComplete', { id: 'android-done', location: '/tmp/f', bytesDownloaded: 1, bytesTotal: 1 })
  native().getExistingDownloadTasks.mockResolvedValueOnce([finished('android-listed')])
  const [task] = await getExistingDownloadTasks()

  expect(task.state).toBe('DONE')
  expect(native().stopTask).not.toHaveBeenCalled()
})
