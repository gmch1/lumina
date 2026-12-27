// The Swift server already caches these three URLs, including ETags and gzip.
// Flatten only the synchronous, single-page export. Refuse unexpected asset paths.
import { parse, serialize } from 'parse5'
import { readFileSync, writeFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
const target = '../Sources/Lumina/Resources/Web'
const doc = parse(readFileSync('out/index.html', 'utf8'))
const html = doc.childNodes.find((n) => n.tagName === 'html')
html.attrs.push({ name: 'lang', value: 'zh-CN' })
const head = html.childNodes.find((n) => n.tagName === 'head')
const js = [],
  css = [],
  used = new Set()
function collect(path, files) {
  if (!path.startsWith('/_next/static/') || path.includes('..')) throw Error(path)
  used.add(path.slice(1))
  files.push(readFileSync('out' + path, 'utf8'))
}
head.childNodes = head.childNodes.filter((el) => {
  const props = Object.fromEntries(el.attrs?.map((a) => [a.name, a.value]) ?? [])
  if (el.tagName === 'script' && props.src) {
    if ('nomodule' in props) return false
    collect(props.src, js)
    if (js.length > 1) return false
    el.attrs.find((a) => a.name === 'src').value = '/assets/app.js'
  }
  if (el.tagName === 'link' && props.rel === 'preload') return false
  if (el.tagName === 'link' && props.rel === 'stylesheet') {
    collect(props.href, css)
    if (css.length > 1) return false
    el.attrs.find((a) => a.name === 'href').value = '/assets/app.css'
  }
  return true
})
const result = serialize(doc)
if (!js.length || !css.length || result.includes('/_next/') || !result.includes('<div id="__next"></div>'))
  throw Error('Unexpected Next export')
for (const file of readdirSync('out/_next/static/chunks', { recursive: true })) {
  if (
    file.endsWith('.js') &&
    !/^(polyfills-|pages\/_error-)/.test(file) &&
    !used.has('_next/static/chunks/' + file)
  )
    throw Error('Unexpected async chunk: ' + file)
}
const bundle = js.join('\n;\n')
if (!bundle.includes('/api/library') || !css.join('').includes('--fs-hero'))
  throw Error('Missing library client or stylesheet')
const license = readFileSync('node_modules/react/LICENSE', 'utf8')
writeFileSync(join(target, 'index.html'), result + '\n')
writeFileSync(join(target, 'app.css'), css.join('\n'))
writeFileSync(join(target, 'app.js'), '/*! React & React DOM\n' + license + '*/\n' + bundle + '\n')
