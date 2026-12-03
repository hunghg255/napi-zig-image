// Shared fixtures for the tests. The images are the ones upstream
// (@napi-rs/image) tests with, copied into test/fixtures.
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

export const FIXTURES = join(fileURLToPath(import.meta.url), '..', 'fixtures')
export const fixture = (name) => readFileSync(join(FIXTURES, name))

export const PNG = fixture('un-optimized.png')
export const JPEG = fixture('un-optimized.jpg')
export const WITH_EXIF_JPG = fixture('with-exif.jpg')
export const ORIENTATION_DIR = join(FIXTURES, 'orientation')
