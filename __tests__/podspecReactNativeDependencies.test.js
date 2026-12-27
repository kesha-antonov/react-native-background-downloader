import { describe, test, expect } from '@jest/globals'
import fs from 'fs'
import path from 'path'

const podspec = fs.readFileSync(
  path.join(__dirname, '../react-native-background-downloader.podspec'),
  'utf8'
)

describe('podspec React Native dependencies', () => {
  test('merges React Native build settings after the New Architecture settings', () => {
    const helper = /^ {2}install_modules_dependencies\(s\)$/m.exec(podspec)
    expect(helper).not.toBeNull()
    expect(podspec).toMatch(/^ {4}s\.compiler_flags\s*=/m)
    expect(podspec).toMatch(/^ {4}s\.pod_target_xcconfig\s*=/m)
    expect(helper.index).toBeGreaterThan(podspec.lastIndexOf('s.compiler_flags'))
    expect(helper.index).toBeGreaterThan(podspec.lastIndexOf('s.pod_target_xcconfig'))
  })
})
