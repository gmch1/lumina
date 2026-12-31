import { useState } from 'react'

function defaultPort(kind, tls) {
  return { smb: 445, nfs: 2049, webdav: tls ? 5006 : 5005, ftps: 21, ftp: 21 }[kind]
}

function usesTLS(form) {
  return form.kind === 'ftps' || (form.kind === 'webdav' && form.useTLS)
}

function parseAddress(raw) {
  if (!/^(smb|https?|davs?|webdav|ftps?|nfs):\/\//i.test(raw.trim())) throw Error('地址协议不支持')
  const url = new URL(raw.trim())
  const scheme = url.protocol.slice(0, -1).toLowerCase()
  const kind = ['http', 'https', 'dav', 'davs', 'webdav'].includes(scheme) ? 'webdav' : scheme
  const useTLS = ['https', 'davs', 'webdav', 'ftps'].includes(scheme)
  const port =
    Number(url.port) || (scheme === 'https' ? 443 : scheme === 'http' ? 80 : defaultPort(kind, useTLS))
  if (!port || !url.hostname) throw Error('无法识别地址')
  const parts = decodeURIComponent(url.pathname).split('/').filter(Boolean)
  const shareOrExport = kind === 'smb' ? parts.shift() || '' : kind === 'nfs' ? '/' + parts.join('/') : ''
  const parsed = {
    kind,
    useTLS,
    host: url.hostname,
    port,
    shareOrExport,
    subpath: kind === 'nfs' ? '' : parts.join('/'),
  }
  const user = decodeURIComponent(url.username)
  if (user) parsed.username = user
  parsed.password = decodeURIComponent(url.password)
  return parsed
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
    allowInsecureTLS: !!src && usesTLS({ kind, useTLS: src.useTLS }) && !!src.allowInsecureTLS,
    contentType: src?.contentType || 'mixed',
  })
  const update = (fields) => {
    setError('')
    set((old) => {
      const next = { ...old, ...fields }
      const changed =
        old.kind !== next.kind ||
        old.host !== next.host ||
        Number(old.port) !== Number(next.port) ||
        usesTLS(old) !== usesTLS(next)
      if (changed || !usesTLS(next)) next.allowInsecureTLS = false
      if (changed && fields.password === undefined) next.password = ''
      return next
    })
  }
  const needsShare = ['smb', 'nfs'].includes(form.kind)
  function parseInput(e) {
    const field = e.target
    if (!field.value.includes('://') || (e.type === 'change' && e.nativeEvent.data?.length === 1))
      return false
    try {
      update(parseAddress(field.value))
      if (field.id === 'asQuickUrl') field.value = ''
      setError('')
      return true
    } catch {
      if (e.type === 'blur') setError('请检查完整的网络地址')
      return false
    }
  }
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
          onBlur={name === 'host' ? parseInput : undefined}
          onChange={(e) => {
            if (name !== 'host' || !parseInput(e)) update({ [name]: e.target.value })
          }}
        />
      </label>
    )
  }
  async function submit(e) {
    e.preventDefault()
    if (busy) return
    if (e.currentTarget.elements.namedItem('asQuickUrl')?.value.trim()) {
      setError('请检查快速粘贴地址，或清空后手动填写')
      return
    }
    const port = form.port === '' ? defaultPort(form.kind, form.useTLS) : Number(form.port)
    if (
      !form.host.trim() ||
      form.host.includes('://') ||
      (needsShare && !form.shareOrExport.trim()) ||
      !Number.isInteger(port) ||
      port < 1 ||
      port > 65535
    ) {
      const missing =
        !form.host.trim() || form.host.includes('://')
          ? 'asHost'
          : needsShare && !form.shareOrExport.trim()
            ? 'asShare'
            : 'asPort'
      setError(
        missing === 'asHost'
          ? '请输入 NAS 的 IP 地址或主机名'
          : missing === 'asShare'
            ? form.kind === 'nfs'
              ? '请输入 NFS 导出路径'
              : '请输入共享文件夹名称'
            : '请输入 1 到 65535 之间的端口号',
      )
      document.getElementById(missing)?.focus()
      return
    }
    const useTLS = usesTLS(form)
    const allowInsecureTLS = useTLS && form.allowInsecureTLS
    if (
      src?.hasPassword &&
      !form.password &&
      form.kind !== 'nfs' &&
      (form.kind !== src.kindRaw ||
        form.host.trim() !== src.host ||
        port !== src.port ||
        form.username.trim() !== src.username ||
        (form.kind === 'webdav' && useTLS !== src.useTLS) ||
        (allowInsecureTLS && !src.allowInsecureTLS))
    ) {
      setError('连接信息已更改，请重新输入密码')
      document.getElementById('asPassword')?.focus()
      return
    }
    setBusy(true)
    setError('')
    try {
      const result = await api.request(src ? '/sources/' + src.id + '/update' : '/sources', {
        ...form,
        port,
        host: form.host.trim(),
        shareOrExport: needsShare ? form.shareOrExport : '',
        useTLS,
        allowInsecureTLS,
      })
      close()
      reload()
      consoleState.poll()
      const summary =
        (src ? '已保存' : '已添加') +
        '「' +
        (result.name || form.name || '媒体库') +
        '」' +
        (result.itemCount != null ? '，共索引 ' + result.itemCount + ' 项' : '')
      toast(
        summary +
          (result.skippedCount ? '，跳过 ' + result.skippedCount + ' 个不可访问路径，已保留原记录' : ''),
      )
    } catch (e) {
      setError(e.message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <div
      className="info-modal open"
      id="addSourceModal"
      onClick={(e) => {
        if (!busy && e.target === e.currentTarget) close()
      }}
    >
      <form className="add-source-card" onSubmit={submit}>
        <div className="info-head">
          <div className="info-title">
            {src ? '编辑' : '添加'}
            {api.token ? '隐私' : ''}媒体库
          </div>
          <button
            className="btn-secondary close-icon"
            aria-label="关闭"
            type="button"
            onClick={close}
            disabled={busy}
          >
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
              {k === 'webdav' ? 'WebDAV' : k.toUpperCase()}
            </button>
          ))}
        </div>
        <div className="as-scroll">
          <p className="source-hint">
            {
              {
                smb: '适用于 Windows 共享、群晖等 NAS。例：smb://nas/电影',
                webdav: '粘贴 NAS 提供的 WebDAV 服务地址。',
                nfs: '请先在 NAS 上允许这台 Mac 访问 NFS 导出目录。',
                ftps: '加密 FTP。通常使用端口 21 或 990。',
                ftp: 'FTP 明文传输账号密码，请仅在可信网络中使用。',
              }[form.kind]
            }
          </p>
          <div className="as-section">
            <input
              id="asQuickUrl"
              className="as-input"
              autoComplete="off"
              placeholder="粘贴完整地址，自动填写下方信息"
              onChange={parseInput}
              onBlur={parseInput}
              onKeyDown={(e) => {
                if (e.key === 'Enter') {
                  e.preventDefault()
                  e.target.blur()
                }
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
                    update({
                      useTLS: e.target.checked,
                      port: [80, 443].includes(Number(form.port))
                        ? e.target.checked
                          ? 443
                          : 80
                        : [0, 5005, 5006].includes(Number(form.port))
                          ? defaultPort('webdav', e.target.checked)
                          : form.port,
                    })
                  }
                />
                使用 HTTPS
              </label>
            )}
            {usesTLS(form) && (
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
                {field(
                  'password',
                  'asPassword',
                  src?.hasPassword ? '密码（连接不变时可留空）' : '密码',
                  'password',
                )}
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
