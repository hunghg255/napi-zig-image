// mozjpeg's SIMD hooks for WebAssembly (SIMD128): the accurate integer
// IDCT (jpeg_idct_islow) and YCbCr -> RGB (ycc_rgb_convert), the two
// largest parts of a JPEG decode there. Both compute exactly what the C
// versions do, a vector at a time: same 32-bit integer arithmetic, same
// rounding, same range limiting (including the C IDCT's shortcuts for
// all-zero columns and rows, taken per lane). Every other hook stays
// jsimd_none.c's "not available".

#include <wasm_simd128.h>

#define jsimd_can_ycc_rgb jsimd_none_can_ycc_rgb
#define jsimd_ycc_rgb_convert jsimd_none_ycc_rgb_convert
#define jsimd_can_idct_islow jsimd_none_can_idct_islow
#define jsimd_idct_islow jsimd_none_idct_islow
#include "jsimd_none.c"
#undef jsimd_can_ycc_rgb
#undef jsimd_ycc_rgb_convert
#undef jsimd_can_idct_islow
#undef jsimd_idct_islow

_Static_assert(BITS_IN_JSAMPLE == 8 && DCTSIZE == 8 && sizeof(JCOEF) == 2, "8-bit samples");
_Static_assert(sizeof(ISLOW_MULT_TYPE) == 4 && sizeof(JLONG) == 4, "32-bit multipliers");

// --- YCbCr -> RGB -----------------------------------------------------------

// jdcolor.c's build_ycc_rgb_table constants (SCALEBITS 16).
#define YCC_FIX(x) ((int)((x) * (1L << 16) + 0.5))

GLOBAL(int)
jsimd_can_ycc_rgb(void)
{
  return 1;
}

static inline v128_t ycc_lanes(v128_t y, v128_t cb, v128_t cr, int which)
{
  // which: 0 red, 1 green, 2 blue; all i32x4.
  if (which == 0)
    return wasm_i32x4_add(y, wasm_i32x4_shr(wasm_i32x4_add(wasm_i32x4_mul(cr, wasm_i32x4_splat(YCC_FIX(1.40200))),
                                                           wasm_i32x4_splat(1 << 15)), 16));
  if (which == 2)
    return wasm_i32x4_add(y, wasm_i32x4_shr(wasm_i32x4_add(wasm_i32x4_mul(cb, wasm_i32x4_splat(YCC_FIX(1.77200))),
                                                           wasm_i32x4_splat(1 << 15)), 16));
  v128_t g = wasm_i32x4_add(wasm_i32x4_mul(cb, wasm_i32x4_splat(-YCC_FIX(0.34414))), wasm_i32x4_splat(1 << 15));
  g = wasm_i32x4_add(g, wasm_i32x4_mul(cr, wasm_i32x4_splat(-YCC_FIX(0.71414))));
  return wasm_i32x4_add(y, wasm_i32x4_shr(g, 16));
}

// 16 i32 lanes (4 vectors) of one channel, clamped to 0..255.
static inline v128_t ycc_channel(const v128_t *y, const v128_t *cb, const v128_t *cr, int which)
{
  v128_t a = wasm_i16x8_narrow_i32x4(ycc_lanes(y[0], cb[0], cr[0], which), ycc_lanes(y[1], cb[1], cr[1], which));
  v128_t b = wasm_i16x8_narrow_i32x4(ycc_lanes(y[2], cb[2], cr[2], which), ycc_lanes(y[3], cb[3], cr[3], which));
  return wasm_u8x16_narrow_i16x8(a, b);
}

static inline void widen16(v128_t v, int center, v128_t *out)
{
  v128_t lo = wasm_u16x8_extend_low_u8x16(v), hi = wasm_u16x8_extend_high_u8x16(v);
  v128_t c = wasm_i32x4_splat(center);
  out[0] = wasm_i32x4_sub(wasm_u32x4_extend_low_u16x8(lo), c);
  out[1] = wasm_i32x4_sub(wasm_u32x4_extend_high_u16x8(lo), c);
  out[2] = wasm_i32x4_sub(wasm_u32x4_extend_low_u16x8(hi), c);
  out[3] = wasm_i32x4_sub(wasm_u32x4_extend_high_u16x8(hi), c);
}

static inline JSAMPLE clamp_sample(int v)
{
  return (JSAMPLE)(v < 0 ? 0 : v > MAXJSAMPLE ? MAXJSAMPLE : v);
}

GLOBAL(void)
jsimd_ycc_rgb_convert(j_decompress_ptr cinfo, JSAMPIMAGE input_buf,
                      JDIMENSION input_row, JSAMPARRAY output_buf,
                      int num_rows)
{
  const int cs = cinfo->out_color_space;
  const int red = rgb_red[cs], green = rgb_green[cs], blue = rgb_blue[cs];
  const int size = rgb_pixelsize[cs];
  // The fourth byte of a 4-byte pixel (an opaque alpha, as jdcolext.c).
  const int alpha = size == 4 ? 6 - red - green - blue : -1;
  const int packed_rgb = size == 3 && red == 0 && green == 1 && blue == 2;
  const JDIMENSION num_cols = cinfo->output_width;

  while (--num_rows >= 0) {
    const JSAMPLE *in0 = input_buf[0][input_row];
    const JSAMPLE *in1 = input_buf[1][input_row];
    const JSAMPLE *in2 = input_buf[2][input_row];
    input_row++;
    JSAMPLE *out = *output_buf++;
    JDIMENSION col = 0;
    for (; col + 16 <= num_cols; col += 16) {
      v128_t y[4], cb[4], cr[4];
      widen16(wasm_v128_load(in0 + col), 0, y);
      widen16(wasm_v128_load(in1 + col), CENTERJSAMPLE, cb);
      widen16(wasm_v128_load(in2 + col), CENTERJSAMPLE, cr);
      v128_t r = ycc_channel(y, cb, cr, 0);
      v128_t g = ycc_channel(y, cb, cr, 1);
      v128_t b = ycc_channel(y, cb, cr, 2);
      if (packed_rgb) {
        v128_t rg_lo = wasm_i8x16_shuffle(r, g, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23);
        v128_t rg_hi = wasm_i8x16_shuffle(r, g, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31);
        v128_t o0 = wasm_i8x16_shuffle(rg_lo, b, 0, 1, 16, 2, 3, 17, 4, 5, 18, 6, 7, 19, 8, 9, 20, 10);
        v128_t t = wasm_i8x16_shuffle(rg_lo, rg_hi, 11, 0, 12, 13, 0, 14, 15, 0, 16, 17, 0, 18, 19, 0, 20, 21);
        v128_t o1 = wasm_i8x16_shuffle(t, b, 0, 21, 2, 3, 22, 5, 6, 23, 8, 9, 24, 11, 12, 25, 14, 15);
        v128_t o2 = wasm_i8x16_shuffle(rg_hi, b, 26, 6, 7, 27, 8, 9, 28, 10, 11, 29, 12, 13, 30, 14, 15, 31);
        wasm_v128_store(out, o0);
        wasm_v128_store(out + 16, o1);
        wasm_v128_store(out + 32, o2);
        out += 48;
      } else {
        JSAMPLE rs[16], gs[16], bs[16];
        wasm_v128_store(rs, r);
        wasm_v128_store(gs, g);
        wasm_v128_store(bs, b);
        for (int i = 0; i < 16; i++, out += size) {
          out[red] = rs[i];
          out[green] = gs[i];
          out[blue] = bs[i];
          if (alpha >= 0) out[alpha] = MAXJSAMPLE;
        }
      }
    }
    for (; col < num_cols; col++, out += size) {
      int y = in0[col], cb = in1[col] - CENTERJSAMPLE, cr = in2[col] - CENTERJSAMPLE;
      out[red] = clamp_sample(y + ((YCC_FIX(1.40200) * cr + (1 << 15)) >> 16));
      out[green] = clamp_sample(y + ((-YCC_FIX(0.34414) * cb + (1 << 15) + -YCC_FIX(0.71414) * cr) >> 16));
      out[blue] = clamp_sample(y + ((YCC_FIX(1.77200) * cb + (1 << 15)) >> 16));
      if (alpha >= 0) out[alpha] = MAXJSAMPLE;
    }
  }
}

// --- accurate integer IDCT --------------------------------------------------

#define IDCT_CONST_BITS 13
#define IDCT_PASS1_BITS 2

GLOBAL(int)
jsimd_can_idct_islow(void)
{
  return 1;
}

#define V_MUL(a, c) wasm_i32x4_mul(a, wasm_i32x4_splat(c))
#define V_DESCALE(x, n) wasm_i32x4_shr(wasm_i32x4_add(x, wasm_i32x4_splat(1 << ((n) - 1))), n)

// jidctint.c's butterfly on four lanes: in[k] is coefficient k (already
// dequantized in the first pass); out[k] gets output k before descaling.
static inline void idct_1d(const v128_t *in, v128_t *out)
{
  v128_t z2 = in[2], z3 = in[6];
  v128_t z1 = V_MUL(wasm_i32x4_add(z2, z3), 4433);            // FIX_0_541196100
  v128_t tmp2 = wasm_i32x4_add(z1, V_MUL(z3, -15137));        // -FIX_1_847759065
  v128_t tmp3 = wasm_i32x4_add(z1, V_MUL(z2, 6270));          // FIX_0_765366865
  v128_t tmp0 = wasm_i32x4_shl(wasm_i32x4_add(in[0], in[4]), IDCT_CONST_BITS);
  v128_t tmp1 = wasm_i32x4_shl(wasm_i32x4_sub(in[0], in[4]), IDCT_CONST_BITS);
  v128_t tmp10 = wasm_i32x4_add(tmp0, tmp3);
  v128_t tmp13 = wasm_i32x4_sub(tmp0, tmp3);
  v128_t tmp11 = wasm_i32x4_add(tmp1, tmp2);
  v128_t tmp12 = wasm_i32x4_sub(tmp1, tmp2);

  tmp0 = in[7];
  tmp1 = in[5];
  tmp2 = in[3];
  tmp3 = in[1];
  z1 = wasm_i32x4_add(tmp0, tmp3);
  z2 = wasm_i32x4_add(tmp1, tmp2);
  z3 = wasm_i32x4_add(tmp0, tmp2);
  v128_t z4 = wasm_i32x4_add(tmp1, tmp3);
  v128_t z5 = V_MUL(wasm_i32x4_add(z3, z4), 9633);            // FIX_1_175875602
  tmp0 = V_MUL(tmp0, 2446);                                   // FIX_0_298631336
  tmp1 = V_MUL(tmp1, 16819);                                  // FIX_2_053119869
  tmp2 = V_MUL(tmp2, 25172);                                  // FIX_3_072711026
  tmp3 = V_MUL(tmp3, 12299);                                  // FIX_1_501321110
  z1 = V_MUL(z1, -7373);                                      // -FIX_0_899976223
  z2 = V_MUL(z2, -20995);                                     // -FIX_2_562915447
  z3 = V_MUL(z3, -16069);                                     // -FIX_1_961570560
  z4 = V_MUL(z4, -3196);                                      // -FIX_0_390180644
  z3 = wasm_i32x4_add(z3, z5);
  z4 = wasm_i32x4_add(z4, z5);
  tmp0 = wasm_i32x4_add(tmp0, wasm_i32x4_add(z1, z3));
  tmp1 = wasm_i32x4_add(tmp1, wasm_i32x4_add(z2, z4));
  tmp2 = wasm_i32x4_add(tmp2, wasm_i32x4_add(z2, z3));
  tmp3 = wasm_i32x4_add(tmp3, wasm_i32x4_add(z1, z4));

  out[0] = wasm_i32x4_add(tmp10, tmp3);
  out[7] = wasm_i32x4_sub(tmp10, tmp3);
  out[1] = wasm_i32x4_add(tmp11, tmp2);
  out[6] = wasm_i32x4_sub(tmp11, tmp2);
  out[2] = wasm_i32x4_add(tmp12, tmp1);
  out[5] = wasm_i32x4_sub(tmp12, tmp1);
  out[3] = wasm_i32x4_add(tmp13, tmp0);
  out[4] = wasm_i32x4_sub(tmp13, tmp0);
}

static inline void transpose4(v128_t *a, v128_t *b, v128_t *c, v128_t *d)
{
  v128_t t0 = wasm_i32x4_shuffle(*a, *b, 0, 4, 1, 5);
  v128_t t1 = wasm_i32x4_shuffle(*c, *d, 0, 4, 1, 5);
  v128_t t2 = wasm_i32x4_shuffle(*a, *b, 2, 6, 3, 7);
  v128_t t3 = wasm_i32x4_shuffle(*c, *d, 2, 6, 3, 7);
  *a = wasm_i32x4_shuffle(t0, t1, 0, 1, 4, 5);
  *b = wasm_i32x4_shuffle(t0, t1, 2, 3, 6, 7);
  *c = wasm_i32x4_shuffle(t2, t3, 0, 1, 4, 5);
  *d = wasm_i32x4_shuffle(t2, t3, 2, 3, 6, 7);
}

// range_limit[x & RANGE_MASK] of the post-IDCT table (jdmaster.c's
// prepare_range_limit_table): x as a 10-bit signed number, plus
// CENTERJSAMPLE, clamped to 0..255 (the clamp is the narrowing later).
static inline v128_t idct_range(v128_t x)
{
  return wasm_i32x4_add(wasm_i32x4_shr(wasm_i32x4_shl(x, 22), 22), wasm_i32x4_splat(CENTERJSAMPLE));
}

GLOBAL(void)
jsimd_idct_islow(j_decompress_ptr cinfo, jpeg_component_info *compptr,
                 JCOEFPTR coef_block, JSAMPARRAY output_buf,
                 JDIMENSION output_col)
{
  const ISLOW_MULT_TYPE *quant = (const ISLOW_MULT_TYPE *)compptr->dct_table;
  // ws[r][h]: workspace row r, columns 4h..4h+3.
  v128_t ws[8][2];

  // Pass 1: columns, four per vector (a lane per column).
  for (int h = 0; h < 2; h++) {
    v128_t in[8], out[8];
    v128_t ac = wasm_i32x4_splat(0);
    for (int r = 0; r < 8; r++) {
      v128_t coef = wasm_i32x4_load16x4(coef_block + r * DCTSIZE + 4 * h);
      if (r > 0) ac = wasm_v128_or(ac, coef);
      in[r] = wasm_i32x4_mul(coef, wasm_v128_load(quant + r * DCTSIZE + 4 * h));
    }
    idct_1d(in, out);
    // Columns whose AC coefficients are all zero: the DC alone, shifted.
    v128_t dc_only = wasm_i32x4_eq(ac, wasm_i32x4_splat(0));
    v128_t dcval = wasm_i32x4_shl(in[0], IDCT_PASS1_BITS);
    for (int r = 0; r < 8; r++)
      ws[r][h] = wasm_v128_bitselect(dcval, V_DESCALE(out[r], IDCT_CONST_BITS - IDCT_PASS1_BITS), dc_only);
  }

  // Pass 2: rows, four per vector (a lane per row).
  v128_t res[2][8];
  for (int g = 0; g < 2; g++) {
    v128_t in[8], out[8];
    for (int h = 0; h < 2; h++) {
      in[4 * h + 0] = ws[4 * g + 0][h];
      in[4 * h + 1] = ws[4 * g + 1][h];
      in[4 * h + 2] = ws[4 * g + 2][h];
      in[4 * h + 3] = ws[4 * g + 3][h];
      transpose4(&in[4 * h + 0], &in[4 * h + 1], &in[4 * h + 2], &in[4 * h + 3]);
    }
    idct_1d(in, out);
    v128_t ac = in[1];
    for (int k = 2; k < 8; k++) ac = wasm_v128_or(ac, in[k]);
    v128_t dc_only = wasm_i32x4_eq(ac, wasm_i32x4_splat(0));
    v128_t dcval = idct_range(V_DESCALE(in[0], IDCT_PASS1_BITS + 3));
    for (int k = 0; k < 8; k++)
      res[g][k] = wasm_v128_bitselect(dcval, idct_range(V_DESCALE(out[k], IDCT_CONST_BITS + IDCT_PASS1_BITS + 3)), dc_only);
  }

  // Back to rows of samples: res[g][k] holds column k of rows 4g..4g+3.
  for (int g = 0; g < 2; g++) {
    transpose4(&res[g][0], &res[g][1], &res[g][2], &res[g][3]);
    transpose4(&res[g][4], &res[g][5], &res[g][6], &res[g][7]);
    // res[g][i] now: row 4g+i, columns 0..3; res[g][4+i]: columns 4..7.
    v128_t r01 = wasm_u8x16_narrow_i16x8(wasm_i16x8_narrow_i32x4(res[g][0], res[g][4]),
                                         wasm_i16x8_narrow_i32x4(res[g][1], res[g][5]));
    v128_t r23 = wasm_u8x16_narrow_i16x8(wasm_i16x8_narrow_i32x4(res[g][2], res[g][6]),
                                         wasm_i16x8_narrow_i32x4(res[g][3], res[g][7]));
    wasm_v128_store64_lane(output_buf[4 * g + 0] + output_col, r01, 0);
    wasm_v128_store64_lane(output_buf[4 * g + 1] + output_col, r01, 1);
    wasm_v128_store64_lane(output_buf[4 * g + 2] + output_col, r23, 0);
    wasm_v128_store64_lane(output_buf[4 * g + 3] + output_col, r23, 1);
  }
}
