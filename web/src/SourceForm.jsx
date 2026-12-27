import { useState } from 'react'

function defaultPort(kind, tls) {
  return { smb: 445, nfs: 2049, webdav: tls ? 5006 : 5005, ftps: 21, ftp: 21 }[kind]
}

function parseAddress(raw) {
  const url = new URL(raw.trim())
  const scheme = url.protocol.slice(0, -1).toLowerCase()
  const kind = ['http', 'https', 'dav', 'davs', 'webdav'].includes(scheme) ? 'webdav' : scheme
  const useTLS = ['https', 'davs', 'webdav', 'ftps'].includes(scheme)
  const port = Number(url.port) || defaultPort(kind, useTLS)
  if (!port || !url.hostname) throw Error('无法识别地址')
  const parts = decodeURIComponent(url.pathname).split('/').filter(Boolean)
  const shareOrExport = kind === 'smb' ? parts.shift() || '' : kind === 'nfs' ? '/' + parts.join('/') : ''
  return {
    kind,
    useTLS,
    host: url.hostname,
    port,
    shareOrExport,
    subpath: kind === 'nfs' ? '' : parts.join('/'),
    username: decodeURIComponent(url.username),
    password: decodeURIComponent(url.password),
  }
}

export default function SourceForm({ api, modal, close, busy, setBusy, reload, consoleState, toast }) {
  const src = modal.item,
    kind = src?.kindRaw || 'smb'
  const [error, setError] = useState('')
  const [form, set] = useState({
    kind,
    port: src?.port || defaultPort(kind, src?.useTLS),
    name: src?.name || '',
    host: src?.host || '',
    shareOrExport: src?.share || '',
    subpath: src?.subpath || '',
    username: src?.username || '',
    password: '',
    useTLS: src?.useTLS ?? true,
    allowInsecureTLS: !!src?.allowInsecureTLS,
    contentType: src?.contentType || 'mixed',
  })
  const update = (fields) => set((old) => ({ ...old, ...fields }))
  const needsShare = ['smb', 'nfs'].includes(form.kind)
  function field(name, id, label, type = 'text') {
    return (
      <label className="as-label" style={{ flex: 1 }}>
        {label}
        <input
          className="as-input"
          type={type}
          id={id}
          autoComplete={type === 'password' ? 'new-password' : 'off'}
          value={form[name]}
          onChange={(e) => update({ [name]: e.target.value })}
        />
      </label>
    )
  }
  async function submit(e) {
    e.preventDefault()
    if (busy) return
    const port = Number(form.port) || defaultPort(form.kind, form.useTLS)
    if (
      !form.host.trim() ||
      (needsShare && !form.shareOrExport.trim()) ||
      !Number.isInteger(port) ||
      port < 1 ||
      port > 65535
    ) {
      setError('请检查主机、共享路径和端口')
      return
    }
    setBusy(true)
    setError('')
    try {
      await api.request(src ? '/sources/' + src.id + '/update' : '/sources', {
        ...form,
        port,
        host: form.host.trim(),
        shareOrExport: needsShare ? form.shareOrExport : '',
        useTLS: form.kind === 'ftps' || (form.kind === 'webdav' && form.useTLS),
      })
      close()
      reload()
      consoleState.poll()
      toast('媒体库已保存')
    } catch (e) {
      setError(e.message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <div className="info-modal open" id="addSourceModal">
      <form className="add-source-card" onSubmit={submit}>
        <div className="info-head">
          <div className="info-title">
            {src ? '编辑' : '添加'}
            {api.token ? '隐私' : ''}媒体库
          </div>
          <button className="btn-secondary" type="button" onClick={close} disabled={busy}>
            ✕
          </button>
        </div>
        <div className="proto-bar">
          {['smb', 'webdav', 'ftps', 'ftp', 'nfs'].map((k) => (
            <button
              key={k}
              type="button"
              data-proto={k}
              className={'proto-tab' + (k === form.kind ? ' active' : '')}
              onClick={() => {
                if (form.kind !== k) update({ kind: k, port: defaultPort(k, true), useTLS: true })
              }}
            >
              {k.toUpperCase()}
            </button>
          ))}
        </div>
        <div className="as-scroll">
          <div className="as-section">
            <input
              id="asQuickUrl"
              className="as-input"
              autoComplete="off"
              placeholder="快速粘贴地址，例如 smb://nas/media"
              onChange={(e) => {
                try {
                  update(parseAddress(e.target.value))
                  e.target.value = ''
                } catch {}
              }}
            />
            <div className="as-row-2">
              {field('host', 'asHost', '主机 / IP')}
              {field('port', 'asPort', '端口', 'number')}
            </div>
            <div className="as-row-2">
              {needsShare &&
                field('shareOrExport', 'asShare', form.kind === 'nfs' ? '导出路径' : '共享文件夹')}
              {field('subpath', 'asSubpath', '子目录')}
            </div>
            {form.host && (
              <div className="as-preview">
                <span className="as-preview-v">
                  {form.host}:{form.port}/
                  {[needsShare && form.shareOrExport, form.subpath].filter(Boolean).join('/')}
                </span>
              </div>
            )}
            {form.kind === 'webdav' && (
              <label className="as-check">
                <input
                  type="checkbox"
                  checked={form.useTLS}
                  onChange={(e) =>
                    update({ useTLS: e.target.checked, port: defaultPort('webdav', e.target.checked) })
                  }
                />
                使用 HTTPS
              </label>
            )}
            {(form.kind === 'ftps' || (form.kind === 'webdav' && form.useTLS)) && (
              <label className="as-check">
                <input
                  type="checkbox"
                  checked={form.allowInsecureTLS}
                  onChange={(e) => update({ allowInsecureTLS: e.target.checked })}
                />
                跳过证书验证（有风险）
              </label>
            )}
            {form.kind !== 'nfs' && (
              <div className="as-row-2">
                {field('username', 'asUsername', '用户名')}
                {field('password', 'asPassword', src?.hasPassword ? '密码（留空保留）' : '密码', 'password')}
              </div>
            )}
          </div>
          <div className="as-section">
            <div className="proto-bar">
              {Object.entries({
                mixed: '混合影视',
                movies: '电影',
                shows: '剧集',
                homeMedia: '家庭媒体',
              }).map(([k, v]) => (
                <button
                  type="button"
                  key={k}
                  className={'proto-tab' + (form.contentType === k ? ' active' : '')}
                  onClick={() => update({ contentType: k })}
                >
                  {v}
                </button>
              ))}
            </div>
            {field('name', 'asDisplayName', '媒体库名称（可选）')}
            {src && <p className="as-label">更换地址或目录会重建索引，旧进度和字幕关联将丢失。</p>}
          </div>
        </div>
        {error && <div className="as-error">{error}</div>}
        <div className="btn-row">
          <button type="button" className="btn-secondary" disabled={busy} onClick={close}>
            取消
          </button>
          <button className="btn-primary" disabled={busy} id="asSubmitBtn">
            {busy ? '正在连接…' : src ? '保存' : '连接并添加'}
          </button>
        </div>
      </form>
    </div>
  )
}
