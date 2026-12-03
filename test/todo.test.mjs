// Upstream test files whose features are not ported yet: listed as todo
// so the gap stays visible in the test report.
import { test } from 'node:test'

test('heic.spec.mjs (HEIC through ImageIO / WIC)', { todo: 'HEIC is not ported yet' })
test('jxl.spec.mjs (JPEG XL decoding)', { todo: 'JPEG XL decoding is not ported yet' })
