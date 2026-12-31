import { execFileSync } from 'node:child_process'
import { resolve } from 'node:path'
for (const name of ['library', 'dlna', 'playback', 'features', 'navigation', 'refresh', 'recovery', 'covers', 'sync'])
  execFileSync(process.execPath, ['../Tests/Web/' + name + '.cjs'], {
    stdio: 'inherit',
    env: { ...process.env, NODE_PATH: resolve('node_modules') },
  })
