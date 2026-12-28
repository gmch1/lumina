// Probe hardware/native HEVC (hvc1) 8-bit Main & 10-bit Main10 capability once per browser session.
// Allows 4K HEVC MP4 direct play & MKV lossless remux (~0% CPU) on Safari, iOS, macOS, Chrome/Edge 107+,
// with automatic 1-shot fallback to H.264 VideoToolbox transcode if an item uses `hev1` or an unsupported profile.
function probe() {
  try {
    const testVid = document.createElement('video')
    const probe = (codec) => {
      const canVideo = testVid.canPlayType(`video/mp4; codecs="${codec}"`)
      if (canVideo !== 'probably' && canVideo !== 'maybe') return false
      if (typeof MediaSource !== 'undefined' && typeof MediaSource.isTypeSupported === 'function') {
        return MediaSource.isTypeSupported(`video/mp4; codecs="${codec}"`)
      }
      return canVideo === 'probably'
    }
    const main8 = probe('hvc1.1.6.L153.B0')
    const main10 = probe('hvc1.2.4.L153.B0')
    return { main8: main8 || main10, main10 }
  } catch {
    return { main8: false, main10: false }
  }
}
const browserHEVCCaps = typeof document === 'undefined' ? {} : probe()

export function browserSupportsHEVCFor(item) {
  if (!item) return false
  const isHDR = !!(item.hdrType && item.hdrType.length > 0)
  return isHDR ? browserHEVCCaps.main10 : browserHEVCCaps.main8
}

export function itemSupportsDirectPlay(item) {
  if (!item) return false
  return !!(item.directPlayable || (browserSupportsHEVCFor(item) && item.directPlayableHEVC))
}

export function itemSupportsRemux(item) {
  if (!item || itemSupportsDirectPlay(item)) return false
  return !!(item.remuxable || (browserSupportsHEVCFor(item) && item.remuxableHEVC))
}

export function diagnostics(item, videoEl, q, forceH264Fallback, qualityLabel, customAudio = false) {
  if (!item) return null

  const allowHEVC = !forceH264Fallback && browserSupportsHEVCFor(item)
  const useDirect = !customAudio && q === 'original' && !forceH264Fallback && itemSupportsDirectPlay(item)
  const useRemux =
    !useDirect &&
    q === 'original' &&
    !forceH264Fallback &&
    (itemSupportsRemux(item) || (customAudio && itemSupportsDirectPlay(item)))
  const vc = String(item.videoCodec || '').toUpperCase()
  const ac = String(item.audioCodec || '').toUpperCase()
  const hdr = String(item.hdrType || '').toUpperCase()
  const isHEVC = vc === 'HEVC' || vc === 'H.265' || vc === 'H265' || vc === 'X265'
  const isDV = hdr === 'DV' || hdr.includes('DOLBY')
  const ext =
    String(item.relativePath || '')
      .split('.')
      .pop()
      ?.toLowerCase() || ''

  let mode = 'transcode'
  let label = '硬件转码'
  let reason = '浏览器不兼容源编码，已启用 Mac VideoToolbox 实时转码 H.264 + AAC'

  if (useDirect) {
    mode = 'direct'
    label = '原画直连'
    reason = `原文件 (${ext.toUpperCase() || 'MP4'} · ${vc || 'H.264'}${ac ? '/' + ac : ''}) 浏览器原生直解，无需转码`
  } else if (useRemux) {
    mode = 'remux'
    label = '无损封装'
    reason = isHEVC
      ? `HEVC 视频流无损直出 (-c:v copy / hvc1)，仅转封装容器与音频为 AAC`
      : `H.264 视频流无损直出 (-c:v copy)，仅转封装容器与音频为 AAC`
  } else if (q !== 'original') {
    const qLabel = qualityLabel
    reason = `手动选择码率档位 (${qLabel})，Mac VideoToolbox 实时转码`
  } else if (forceH264Fallback) {
    reason = '已触发 H.264 兼容回退（浏览器 HEVC 解码异常或手动开启兼容模式）'
  } else if (item.needsTimelineFix) {
    reason = '检测到视频时间戳表异常（B 帧缺 ctts），已自动转码重建时间轴'
  } else if (isDV) {
    reason = '杜比视界 (Dolby Vision) 浏览器不支持直放，已自动转码 H.264 避免偏色'
  } else if ((item.frameRate || 30) > 65) {
    reason = `高帧率源片 (${Math.round(item.frameRate)} fps) 已启用实时转码以保证浏览器流畅`
  } else if (isHEVC && !allowHEVC) {
    reason = '当前浏览器未检测到硬件 HEVC 支持，已自动转码 H.264'
  }

  if (!videoEl) return { mode, label, reason }

  let bufAhead = 0
  try {
    const relCur = videoEl.currentTime || 0
    for (let i = 0; i < videoEl.buffered.length; i++) {
      if (videoEl.buffered.start(i) <= relCur + 0.5 && videoEl.buffered.end(i) >= relCur) {
        bufAhead = Math.max(0, videoEl.buffered.end(i) - relCur)
        break
      }
    }
  } catch {}
  const pq = typeof videoEl.getVideoPlaybackQuality === 'function' ? videoEl.getVideoPlaybackQuality() : null
  const dropped = pq ? `${pq.droppedVideoFrames ?? 0} / ${pq.totalVideoFrames ?? 0}` : '-'
  const outRes =
    videoEl.videoWidth && videoEl.videoHeight ? `${videoEl.videoWidth}×${videoEl.videoHeight}` : '-'
  const srcRes = item.width && item.height ? `${item.width}×${item.height}` : item.resolutionBadge || '-'

  return {
    mode,
    label,
    reason,
    srcRes,
    outRes,
    dropped,
    bufAhead,
    sourceCodec:
      [item.videoCodec, item.hdrType, item.frameRate ? `${Number(item.frameRate).toFixed(1)} fps` : '']
        .filter(Boolean)
        .join(' · ') || '-',
    audioCodec: item.audioCodec || '-',
    protocol: [item.sourceKind, item.sourceName].filter(Boolean).join(' · ') || '-',
    hevcSupport: browserHEVCCaps.main10
      ? '支持 HEVC 8/10-bit'
      : browserHEVCCaps.main8
        ? '支持 HEVC 8-bit'
        : '不支持（回退 H.264）',
    qualityLabel: qualityLabel,
  }
}

export function copyTextReliable(text) {
  if (navigator.clipboard && window.isSecureContext) {
    return navigator.clipboard
      .writeText(text)
      .then(() => true)
      .catch(() => fallbackCopyText(text))
  }
  return Promise.resolve(fallbackCopyText(text))
}

function fallbackCopyText(text) {
  try {
    const host = document.fullscreenElement || document.body
    const ta = document.createElement('textarea')
    ta.value = text
    ta.setAttribute('readonly', '')
    ta.style.position = 'fixed'
    ta.style.opacity = '0'
    ta.style.left = '-9999px'
    host.appendChild(ta)
    ta.select()
    const ok = document.execCommand('copy')
    host.removeChild(ta)
    return ok
  } catch {
    return false
  }
}
