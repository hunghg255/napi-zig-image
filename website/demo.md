---
layout: page
sidebar: false
title: Live demo
description: napi-zig-image's WebAssembly build in your browser - resize, filter and encode images to WebP, AVIF, JPEG and PNG, without uploading anything.
---

<header class="demo-head">
  <h1>Try it in the browser</h1>
  <p>This page runs napi-zig-image's WebAssembly build (wasm32-wasi-threads) in a Web Worker. Your images stay on your device: nothing is uploaded.</p>
</header>

<ClientOnly>
  <Demo />
</ClientOnly>
