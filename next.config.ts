/** @type {import('next').NextConfig} */
const nextConfig = {
  poweredByHeader: false,
  allowedDevOrigins: ['127.0.0.1', 'localhost'],
  outputFileTracingIncludes: {
    '/api/internal/worker': ['./ontology/shapes.ttl'],
    '/api/agents/documents': ['./lib/operations/document-extractor.mjs', './node_modules/pdfjs-dist/**/*', './node_modules/@napi-rs/canvas*/**/*',
      './node_modules/papaparse/**/*', './node_modules/yauzl/**/*', './node_modules/saxes/**/*', './node_modules/xmlchars/**/*',
      './node_modules/buffer-crc32/**/*', './node_modules/pend/**/*', './node_modules/undici/**/*'],
  },
  images: {
    maximumRedirects: 0,
    remotePatterns: [
      {
        protocol: 'https',
        hostname: '**.supabase.co',
        pathname: '/storage/v1/object/public/**',
      },
    ],
  },
  async headers() {
    return [
      {
        source: '/(.*)',
        headers: [
          {
            key: 'X-Frame-Options',
            value: 'DENY',
          },
          {
            key: 'X-Content-Type-Options',
            value: 'nosniff',
          },
          {
            key: 'Referrer-Policy',
            value: 'no-referrer',
          },
          {
            key: 'Strict-Transport-Security',
            value: 'max-age=31536000; includeSubDomains; preload',
          },
        ],
      },
    ]
  },
  devIndicators: false,
  turbopack: {},
}

export default nextConfig
