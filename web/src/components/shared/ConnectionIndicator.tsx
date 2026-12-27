import { useEffect, useState } from 'react'
import { useConnectionStatus } from '@/stores'
import { cn } from '@/lib/utils'

// Long enough for the first connect and a quick reconnect to pass unnoticed.
const SHOW_AFTER_MS = 2500

/** Live updates are the normal state, so this shows only while they are slow or down. */
export function ConnectionIndicator() {
  const { status, quality } = useConnectionStatus()
  const live = status === 'connected' && quality === 'good'
  const [late, setLate] = useState(false)

  useEffect(() => {
    if (live) {
      setLate(false)
      return
    }
    const t = setTimeout(() => setLate(true), SHOW_AFTER_MS)
    return () => clearTimeout(t)
  }, [live])

  if (live || !late) return null

  const down = status === 'disconnected' || (status === 'connected' && quality === 'poor')
  const label =
    status === 'connecting'
      ? 'Reconnecting'
      : status === 'disconnected'
        ? 'Disconnected'
        : quality === 'poor'
          ? 'Poor connection'
          : 'Slow connection'

  return (
    <div role="status" title={label} className="flex items-center gap-2 px-1.5">
      <span className={cn('size-2 shrink-0 rounded-full', down ? 'bg-red-500' : 'bg-amber-500')} />
      <span className="sr-only sm:not-sr-only text-[12.5px] text-slate-600 whitespace-nowrap">{label}</span>
    </div>
  )
}
