---
layout: page
sidebar: false
title: Demo trực tiếp
description: Bản build WebAssembly của napi-zig-image chạy ngay trong trình duyệt - resize, lọc và mã hoá ảnh sang WebP, AVIF, JPEG, PNG mà không cần tải lên đâu cả.
---

<header class="demo-head">
  <h1>Dùng thử ngay trong trình duyệt</h1>
  <p>Trang này chạy bản build WebAssembly (wasm32-wasi-threads) của napi-zig-image trong một Web Worker. Ảnh của bạn ở yên trên máy: không có gì được tải lên.</p>
</header>

<ClientOnly>
  <Demo />
</ClientOnly>
