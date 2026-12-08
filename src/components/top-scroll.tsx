import { useEffect, useRef, useState } from 'react'
import type { ReactNode } from 'react'

/**
 * 宽表格的横向滚动条同时放在表格「上方」(与底部滚动条双向同步),不用滚到表格底部才能左右拖。
 * children 应是裸 <table>(不要用 ui/table 的 <Table>,它自带一层滚动容器)。
 * scrollToEnd:首次加载 / resetKey 变化时自动滚到最右(如学生报表的最新周)。
 */
export function TopScroll({
  children,
  resetKey = '',
  scrollToEnd = false,
}: {
  children: ReactNode
  resetKey?: string
  scrollToEnd?: boolean
}) {
  const topRef = useRef<HTMLDivElement>(null)
  const bodyRef = useRef<HTMLDivElement>(null)
  const [width, setWidth] = useState(0)
  const [overflowing, setOverflowing] = useState(false)

  // 跟踪表格实际宽度,让上方滚动条长度一致;表格不超宽时不显示上方滚动条
  useEffect(() => {
    const body = bodyRef.current
    if (!body) return
    const ro = new ResizeObserver(() => {
      setWidth(body.scrollWidth)
      setOverflowing(body.scrollWidth > body.clientWidth + 1)
    })
    ro.observe(body)
    if (body.firstElementChild) ro.observe(body.firstElementChild)
    return () => ro.disconnect()
  }, [])

  // 每个 resetKey 只自动滚一次,之后不打扰用户手动位置
  const scrolledFor = useRef<string | null>(null)
  useEffect(() => {
    const body = bodyRef.current
    if (!scrollToEnd || !body || width === 0 || scrolledFor.current === resetKey) return
    body.scrollLeft = body.scrollWidth
    scrolledFor.current = resetKey
  }, [scrollToEnd, resetKey, width])

  function sync(from: HTMLDivElement | null, to: HTMLDivElement | null) {
    if (from && to && to.scrollLeft !== from.scrollLeft) to.scrollLeft = from.scrollLeft
  }

  return (
    <div className="rounded-md border">
      <div
        ref={topRef}
        className={overflowing ? 'overflow-x-auto overflow-y-hidden border-b' : 'hidden'}
        onScroll={() => sync(topRef.current, bodyRef.current)}
      >
        <div style={{ width, height: 1 }} />
      </div>
      <div
        ref={bodyRef}
        className="overflow-x-auto"
        onScroll={() => sync(bodyRef.current, topRef.current)}
      >
        {children}
      </div>
    </div>
  )
}
