import { useMemo, useLayoutEffect, useRef, useEffect } from 'react'

export const tokenKey = 'lumina.web.private.token'
export const tabId = () =>
  globalThis.crypto?.randomUUID?.() || Date.now().toString(36) + '-' + Math.random().toString(36).slice(2)

export function useEvent(fn) {
  const ref = useRef(fn)
  useLayoutEffect(() => {
    ref.current = fn
  })
  return useMemo(
    () =>
      (...args) =>
        ref.current(...args),
    [],
  )
}

export function useKey(fn) {
  const handler = useEvent(fn)
  useEffect(() => {
    window.addEventListener('keydown', handler)
    return () => window.removeEventListener('keydown', handler)
  }, [handler])
}

export async function json(url, options = {}) {
  return readJSON(await fetch(url, options))
}

export async function publicLibrary(tag, signal) {
  const res = await fetch(tag ? '/api/library?delta=1' : '/api/library', {
    signal,
    cache: 'no-store',
    headers: tag ? { 'If-None-Match': tag } : {},
  })
  if (tag && res.status === 304) return { tag, data: null }
  const next = res.headers.get('etag')
  return { tag: next?.startsWith('"lib-v8-') ? next : null, data: await readJSON(res) }
}

async function readJSON(res) {
  const data = await res.json().catch(() => null)
  if (!res.ok || !data)
    throw Object.assign(new Error(data?.error || '无法连接 Mac 服务（' + res.status + '）'), {
      status: res.status,
      cooldown: data?.cooldownSeconds,
    })
  return data
}

export function post(body, headers = {}, extra = {}) {
  return {
    method: 'POST',
    headers: { ...headers, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
    ...extra,
  }
}

// Each space owns its reads. Teardown invalidates even a response that has already left fetch.
export function useSession(token, expire) {
  const session = useMemo(() => {
    const prefix = token ? '/api/private' : '/api'
    const headers = token ? { 'X-Lumina-Private-Token': token } : {}
    let writes = Promise.resolve()
    const api = {
      prefix,
      headers,
      token,
      controller: null,
      async mediaStatus(url, signal) {
        const lifetime = api.controller.signal
        lifetime.throwIfAborted()
        signal.throwIfAborted()
        const controller = new AbortController()
        const abort = () => controller.abort()
        lifetime.addEventListener('abort', abort)
        signal.addEventListener('abort', abort)
        try {
          const res = await fetch(url, {
            method: 'HEAD',
            cache: 'no-store',
            redirect: 'error',
            signal: controller.signal,
          })
          controller.signal.throwIfAborted()
          if (token && [401, 403].includes(res.status)) expire()
          return res.status
        } finally {
          lifetime.removeEventListener('abort', abort)
          signal.removeEventListener('abort', abort)
        }
      },
      async request(path, body, signal) {
        const lifetime = api.controller.signal
        lifetime.throwIfAborted()
        signal?.throwIfAborted()
        const controller = signal ? new AbortController() : null
        const abort = controller ? () => controller.abort() : null
        if (controller) {
          lifetime.addEventListener('abort', abort)
          signal.addEventListener('abort', abort)
        }
        try {
          const options = body === undefined ? { headers } : post(body, headers)
          const url = path === '/library' ? (token ? '/api/private/library' : '/api/library') : prefix + path
          const data = await json(url, { ...options, signal: controller ? controller.signal : lifetime, cache: 'no-store' })
          lifetime.throwIfAborted()
          signal?.throwIfAborted()
          return data
        } catch (e) {
          lifetime.throwIfAborted()
          if (token && [401, 403].includes(e.status) && !(path === '/items/delete' && e.status === 403))
            expire()
          throw e
        } finally {
          if (controller) {
            lifetime.removeEventListener('abort', abort)
            signal.removeEventListener('abort', abort)
          }
        }
      },
      playback(item, action, fields = {}, keepalive = false, session = null) {
        const lifetime = api.controller.signal
        const send = async () => {
          lifetime.throwIfAborted()
          if (session) {
            const owner = await session
            if (owner?.superseded) return owner
            if (!owner?.ticket) throw new Error('播放会话未建立')
            fields = { ...fields, ticket: owner.ticket }
          }
          const retry = action === 'progress' && !keepalive && !token
          for (let attempt = 0; ; attempt++) {
            lifetime.throwIfAborted()
            try {
              return await json(
                prefix + '/items/' + item.id + '/' + action,
                post({ fingerprint: item.fingerprint, ...fields }, headers, {
                  keepalive,
                  signal: AbortSignal.timeout?.(6000),
                }),
              )
            } catch (e) {
              if (!lifetime.aborted && token && [401, 403].includes(e.status)) expire()
              if (!retry || attempt >= 2 || (e.status && e.status < 500)) throw e
              await new Promise((resolve) => setTimeout(resolve, 500 * (attempt + 1)))
            }
          }
        }
        if (keepalive) {
          const result = send()
          writes = Promise.allSettled([writes, result]).then(() => {})
          return result
        }
        const result = writes.then(send)
        writes = result.catch(() => {})
        return result
      },
      afterWrites(fn) {
        const lifetime = api.controller.signal
        writes.then(() => {
          if (!lifetime.aborted) fn()
        })
      },
    }
    return api
  }, [token, expire])
  useLayoutEffect(() => {
    const controller = (session.controller = new AbortController())
    return () => controller.abort()
  }, [session])
  return session
}
