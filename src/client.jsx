import React, { useEffect, useState } from 'react'

// Local credit proxy started next to the WorkBuddy gateway (D:\deepseek\plugins\workbuddy-credit-proxy).
const ORIGIN = 'http://127.0.0.1:7864'
const POLL_MS = 10000

function fmtCredits(value) {
  const n = Number(value)
  if (!Number.isFinite(n)) return '–'
  return String(Number(n.toFixed(2)))
}

function BoltIcon({ size = 12 }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="currentColor" aria-hidden="true" style={{ flex: 'none' }}>
      <path d="M13 2 3 14h7l-1 8 10-12h-7l1-8Z" />
    </svg>
  )
}

function useCreditStatus() {
  const [state, setState] = useState({ phase: 'loading', data: null, error: null })
  const [tick, setTick] = useState(0)

  useEffect(() => {
    let alive = true
    let timer
    let retry = 0
    const load = async () => {
      const ctrl = new AbortController()
      const to = setTimeout(() => ctrl.abort(), 4000)
      try {
        const res = await fetch(`${ORIGIN}/credits/status`, { signal: ctrl.signal, cache: 'no-store' })
        if (!res.ok) throw new Error(`HTTP ${res.status}`)
        const data = await res.json()
        if (!alive) return
        if (data && data.ok) setState({ phase: 'online', data, error: null })
        else setState({ phase: 'offline', data: null, error: 'gateway status unavailable' })
      } catch (error) {
        if (alive) setState({ phase: 'offline', data: null, error: error && error.message ? error.message : 'unreachable' })
      } finally {
        clearTimeout(to)
        if (alive) {
          retry = 0
          timer = setTimeout(load, POLL_MS)
        }
      }
    }
    load()
    return () => { alive = false; clearTimeout(timer) }
  }, [tick])

  return { ...state, refresh: () => setTick(t => t + 1) }
}

function statusTitle(data) {
  const lines = ['WorkBuddy 积分（点击刷新）']
  for (const a of data.accounts || []) {
    const realm = a.realm ? `/${a.realm}` : ''
    const expiry = a.creditsExpiring ? `，即将过期 ${fmtCredits(a.creditsExpiring)}` : ''
    lines.push(`${a.nickname || a.uid}${realm}: ${fmtCredits(a.credits)} / ${fmtCredits(a.creditsTotal)}${expiry}`)
  }
  lines.push(`今日已用 ${fmtCredits(data.todayCredits)} 积分`)
  return lines.join('\n')
}

/** Right-aligned Session header badge: remaining WorkBuddy credits. */
function HeaderCredits() {
  const { phase, data, error, refresh } = useCreditStatus()

  const base = {
    display: 'inline-flex',
    alignItems: 'center',
    gap: '5px',
    height: '26px',
    padding: '0 9px',
    border: '0',
    borderRadius: '13px',
    fontSize: '12px',
    lineHeight: '1',
    fontFamily: 'inherit',
    whiteSpace: 'nowrap',
    cursor: 'pointer',
    background: 'var(--dsw-alias-interactive-bg-hover, rgba(127,127,127,0.12))',
    color: 'var(--dsw-alias-label-secondary, #8a8f98)',
    userSelect: 'none',
  }

  if (phase === 'loading') return null

  if (phase === 'offline') {
    return (
      <button
        type="button"
        onClick={refresh}
        title={`WorkBuddy 积分服务离线（${error || 'unknown'}）\n请运行桌面快捷方式「WorkBuddy 服务管理」启动服务，点击重试。`}
        style={{ ...base, color: 'var(--dsw-alias-label-tertiary, #8a8f98)' }}
      >
        <BoltIcon />
        <span>WorkBuddy 积分离线</span>
      </button>
    )
  }

  return (
    <button type="button" onClick={refresh} title={statusTitle(data)} style={base}>
      <BoltIcon />
      <span>剩余 {fmtCredits(data.remaining)} 积分</span>
    </button>
  )
}

/** Turn-tail chip: credits consumed by WorkBuddy requests belonging to this turn. */
function TurnCredit({ turn }) {
  const start = turn && turn.start ? turn.start.time : undefined
  const end = turn && turn.end ? turn.end.time : undefined
  const [info, setInfo] = useState(null)

  useEffect(() => {
    if (!Number.isFinite(start) || !Number.isFinite(end)) return undefined
    let alive = true
    const ctrl = new AbortController()
    const to = setTimeout(() => ctrl.abort(), 5000)
    fetch(`${ORIGIN}/credits/requests?since=${start}&until=${end}`, { signal: ctrl.signal, cache: 'no-store' })
      .then(res => (res.ok ? res.json() : Promise.reject(new Error(`HTTP ${res.status}`))))
      .then(data => { if (alive) setInfo(data) })
      .catch(() => {})
      .finally(() => clearTimeout(to))
    return () => { alive = false; clearTimeout(to); ctrl.abort() }
  }, [start, end])

  if (!info || !info.count) return null

  const models = [...new Set((info.requests || []).map(r => r.model).filter(Boolean))]
  const title = [
    `本轮 WorkBuddy 调用 ${info.count} 次`,
    `积分 ${fmtCredits(info.credits)}${info.original ? `（原价 ${fmtCredits(info.original)}）` : ''}`,
    `输入 ${info.promptTokens} tokens，输出 ${info.completionTokens} tokens`,
    models.length ? `模型：${models.join(', ')}` : '',
  ].filter(Boolean).join('\n')

  return (
    <span
      data-workbuddy-turn-credits={fmtCredits(info.credits)}
      title={title}
      style={{
        display: 'inline-flex',
        alignItems: 'center',
        gap: '4px',
        fontSize: '12px',
        lineHeight: '18px',
        whiteSpace: 'nowrap',
        color: 'var(--dsw-alias-label-tertiary, #8a8f98)',
        userSelect: 'none',
      }}
    >
      <BoltIcon size={11} />
      <span>本轮 {fmtCredits(info.credits)} 积分</span>
    </span>
  )
}

export const inject = ['slots']

export function apply(ctx) {
  ctx.slots.inject('conversation.chat.turnTail', () => ctx.slots.register({
    name: 'conversation.chat.turnTail',
    id: 'workbuddy-turn-credits',
    // Before the built-in schedule card (order 20) so credit info stays close to the actions.
    order: 10,
  }, TurnCredit))

  ctx.slots.inject('conversation.session.header.utilities', () => ctx.slots.register({
    name: 'conversation.session.header.utilities',
    id: 'workbuddy-header-credits',
    // Left of the schedule shortcut (order -5) and the overflow menu (order 0).
    order: -6,
  }, HeaderCredits))
}
