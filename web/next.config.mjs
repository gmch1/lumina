import { createHash } from 'node:crypto'
import { readFileSync, readdirSync } from 'node:fs'

const api = process.env.LUMINA_API || 'http://127.0.0.1:8096'
const dev = process.env.NODE_ENV === 'development'
export default {
  output: dev ? undefined : 'export',
  // Identical inputs should not rewrite the Swift bundle on each build.
  generateBuildId() {
    const hash = createHash('sha256')
    for (const file of [
      'package-lock.json',
      'next.config.mjs',
      'styles.css',
      'scripts/package.mjs',
      ...['src', 'pages']
        .flatMap((dir) =>
          readdirSync(dir)
            .filter((n) => /\.jsx?$/.test(n))
            .map((n) => dir + '/' + n),
        )
        .sort(),
    ]) {
      hash.update(file).update(readFileSync(file))
    }
    return hash.digest('hex').slice(0, 20)
  },
  reactStrictMode: true,
  devIndicators: false,
  ...(dev && {
    async rewrites() {
      return {
        afterFiles: [{ source: '/api/:path*', destination: api + '/api/:path*' }],
        fallback: [{ source: '/:path*', destination: '/' }],
      }
    },
  }),
}
