import { defineConfig, type DefaultTheme } from 'vitepress'

const repo = 'https://github.com/hunghg255/napi-zig-image'
const base = '/napi-zig-image/'

function sidebar(vi: boolean): DefaultTheme.Sidebar {
  const p = vi ? '/vi' : ''
  const t = (en: string, viText: string) => (vi ? viText : en)
  return [
    {
      text: t('Guide', 'Hướng dẫn'),
      items: [
        { text: t('Getting started', 'Bắt đầu'), link: `${p}/guide/getting-started` },
        { text: t('WebAssembly & browsers', 'WebAssembly & trình duyệt'), link: `${p}/guide/webassembly` },
        { text: t('Differences from @napi-rs/image', 'Khác biệt so với @napi-rs/image'), link: `${p}/guide/differences` },
      ],
    },
    {
      text: t('Reference', 'Tham khảo'),
      items: [
        { text: 'Transformer', link: `${p}/reference/transformer` },
        { text: t('Optimizers', 'Hàm tối ưu'), link: `${p}/reference/optimizers` },
        { text: t('Enums & option types', 'Enum & kiểu tuỳ chọn'), link: `${p}/reference/types` },
        { text: t('Formats', 'Định dạng'), link: `${p}/reference/formats` },
      ],
    },
    {
      text: t('Numbers', 'Số liệu'),
      items: [{ text: t('Benchmarks', 'Benchmark'), link: `${p}/benchmarks` }],
    },
    {
      text: t('Try it', 'Dùng thử'),
      items: [{ text: t('Live demo', 'Demo trực tiếp'), link: `${p}/demo` }],
    },
  ]
}

function nav(vi: boolean): DefaultTheme.NavItem[] {
  const p = vi ? '/vi' : ''
  return [
    { text: vi ? 'Hướng dẫn' : 'Guide', link: `${p}/guide/getting-started`, activeMatch: `^${p}/guide/` },
    { text: 'API', link: `${p}/reference/transformer`, activeMatch: `^${p}/reference/` },
    { text: vi ? 'Benchmark' : 'Benchmarks', link: `${p}/benchmarks` },
    { text: vi ? 'Demo' : 'Demo', link: `${p}/demo` },
  ]
}

export default defineConfig({
  title: 'napi-zig-image',
  description: 'Image processing for Node.js, Bun, Deno and browsers, written in Zig: the @napi-rs/image API on mozjpeg, libwebp, libavif and libjxl.',
  base,
  cleanUrls: true,
  lastUpdated: false,
  head: [
    ['link', { rel: 'icon', type: 'image/svg+xml', href: `${base}logo.svg` }],
    ['meta', { name: 'theme-color', content: '#383D96' }],
  ],
  sitemap: { hostname: `https://hunghg255.github.io${base}` },
  markdown: {
    theme: { light: 'github-light', dark: 'github-dark' },
  },
  vite: {
    // The demo's worker uses dynamic import() and top-level await.
    worker: { format: 'es' },
    build: { target: 'es2022' },
  },
  themeConfig: {
    logo: '/logo.svg',
    socialLinks: [
      { icon: 'github', link: repo },
      { icon: 'npm', link: 'https://www.npmjs.com/package/@hunghg255/napi-zig-image' },
    ],
    search: {
      provider: 'local',
      options: {
        locales: {
          vi: {
            translations: {
              button: { buttonText: 'Tìm kiếm', buttonAriaLabel: 'Tìm kiếm' },
              modal: {
                noResultsText: 'Không có kết quả cho',
                resetButtonTitle: 'Xoá',
                footer: { selectText: 'chọn', navigateText: 'di chuyển', closeText: 'đóng' },
              },
            },
          },
        },
      },
    },
    footer: {
      message: 'MIT License. A port of @napi-rs/image by LongYinan, built with napi-zig.',
    },
  },
  locales: {
    root: {
      label: 'English',
      lang: 'en-US',
      themeConfig: { nav: nav(false), sidebar: sidebar(false) },
    },
    vi: {
      label: 'Tiếng Việt',
      lang: 'vi-VN',
      description: 'Xử lý ảnh cho Node.js, Bun, Deno và trình duyệt, viết bằng Zig: API của @napi-rs/image trên mozjpeg, libwebp, libavif và libjxl.',
      themeConfig: {
        nav: nav(true),
        sidebar: sidebar(true),
        docFooter: { prev: 'Trang trước', next: 'Trang sau' },
        outline: { label: 'Trên trang này' },
        returnToTopLabel: 'Lên đầu trang',
        sidebarMenuLabel: 'Mục lục',
        darkModeSwitchLabel: 'Giao diện',
        lightModeSwitchTitle: 'Chuyển sang giao diện sáng',
        darkModeSwitchTitle: 'Chuyển sang giao diện tối',
        langMenuLabel: 'Đổi ngôn ngữ',
        notFound: {
          title: 'KHÔNG TÌM THẤY TRANG',
          quote: 'Trang này không có ở đây.',
          linkText: 'Về trang chủ',
        },
        footer: {
          message: 'Giấy phép MIT. Bản port của @napi-rs/image (LongYinan), xây dựng bằng napi-zig.',
        },
      },
    },
  },
})
