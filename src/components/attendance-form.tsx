import { useCallback, useEffect, useRef, useState } from 'react'
import { toast } from 'sonner'
import { useSaveAttendance } from '@/hooks/use-attendance'
import type { AttendanceUpsert } from '@/hooks/use-attendance'
import type { AttendanceRecord } from '@/types'
import type { GroupStudent } from '@/hooks/use-groups'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'

interface RowState {
  contribution: number | null
  notes: string
}

interface Props {
  students: GroupStudent[]
  existing: AttendanceRecord[]
  groupId: string
  sessionDate: string
  volunteerId: string
  isAdmin: boolean // 管理员修改时保留原记录人(不把志愿者的出勤统计改到管理员名下)
}

const EMPTY_ROW: RowState = { contribution: null, notes: '' }

const RUBRIC: {
  score: number
  dot: string
  title: string
  looksLike: string
  contribution: string
}[] = [
  {
    score: 0,
    dot: 'bg-muted-foreground',
    title: 'No Participation',
    looksLike: 'Camera is off, absent, or completely silent, or missed one session.',
    contribution: 'None.',
  },
  {
    score: 1,
    dot: 'bg-chart-4',
    title: 'Minimal Participation',
    looksLike: 'Camera is on, but mostly just watching.',
    contribution: 'Repeating what others said, off-topic comments, or showing a lack of understanding.',
  },
  {
    score: 2,
    dot: 'bg-brand',
    title: 'Satisfactory Participation',
    looksLike: 'Camera is on, present, and prepared.',
    contribution:
      'Answers the question correctly, but relies heavily on notes or readings without much personal thought.',
  },
  {
    score: 3,
    dot: 'bg-brand-green',
    title: 'Excellent Participation',
    looksLike: 'Camera is on and highly engaged the whole time.',
    contribution:
      'Shares original ideas, connects the topic to real life or ministry, and helps move the group conversation forward.',
  },
]

export function AttendanceForm({
  students,
  existing,
  groupId,
  sessionDate,
  volunteerId,
  isAdmin,
}: Props) {
  const save = useSaveAttendance()

  // useState 初始化器从已有记录构建表单；父组件用 key={groupId:date} 控制重挂载。
  const [rows, setRows] = useState<Record<string, RowState>>(() => {
    const map: Record<string, RowState> = {}
    for (const s of students) {
      const ex = existing.find((e) => e.student_id === s.id)
      map[s.id] = { contribution: ex?.contribution ?? null, notes: ex?.notes ?? '' }
    }
    return map
  })

  // 自动保存:改动后防抖 ~1.2s 触发 upsert。rowsRef 始终保存最新值,供保存时读取。
  // 只保存「改动过的学员」(dirtyIds):不会用本页的旧值覆盖别人刚录的其他学员,
  // 也不会把整组的记录人(volunteer_id → Sessions attended)改成最后保存的人。
  const rowsRef = useRef(rows)
  const timerRef = useRef<number | null>(null)
  const dirtyIds = useRef<Set<string>>(new Set())
  const inFlight = useRef(false) // 保存串行:同一时刻只发一个请求,避免旧快照晚到覆盖新值
  const persistRef = useRef<() => Promise<void>>(async () => {}) // 定时器总是调用最新的 persist
  const [status, setStatus] = useState<'idle' | 'saving' | 'saved' | 'error'>('idle')

  // 原记录人:管理员修改时沿用(志愿者只能写自己,由 RLS 保证)
  const recorderOf = useRef(new Map(existing.map((e) => [e.student_id, e.volunteer_id])))

  const buildPayload = useCallback(
    (ids: string[]): AttendanceUpsert[] =>
      ids.map((id) => ({
        group_id: groupId,
        student_id: id,
        volunteer_id: (isAdmin && recorderOf.current.get(id)) || volunteerId,
        session_date: sessionDate,
        contribution: rowsRef.current[id]?.contribution ?? null,
        notes: rowsRef.current[id]?.notes ?? '',
      })),
    [groupId, volunteerId, sessionDate, isAdmin],
  )

  const persist = useCallback(async () => {
    if (timerRef.current) {
      window.clearTimeout(timerRef.current)
      timerRef.current = null
    }
    if (inFlight.current || dirtyIds.current.size === 0) return
    const ids = [...dirtyIds.current]
    dirtyIds.current.clear() // 请求途中再改的学员会重新进入 dirtyIds,下一轮再存
    inFlight.current = true
    setStatus('saving')
    let ok = false
    try {
      await save.mutateAsync(buildPayload(ids))
      ok = true
      for (const id of ids) if (!recorderOf.current.has(id)) recorderOf.current.set(id, volunteerId)
      setStatus(dirtyIds.current.size > 0 ? 'saving' : 'saved')
    } catch (e) {
      // 失败不自动重试(避免同一个错误反复弹出);下次编辑或点「Save now」时再存
      for (const id of ids) dirtyIds.current.add(id)
      setStatus('error')
      toast.error(`Couldn't save: ${(e as Error).message}`)
    } finally {
      inFlight.current = false
    }
    // 保存成功,且保存期间又有改动 → 接着存(不等下一次输入)
    if (ok && dirtyIds.current.size > 0 && !timerRef.current) {
      timerRef.current = window.setTimeout(() => void persistRef.current(), 300)
    }
  }, [save, buildPayload, volunteerId])

  useEffect(() => {
    persistRef.current = persist
  }, [persist])

  function update(studentId: string, patch: Partial<RowState>) {
    const cur = rowsRef.current[studentId] ?? EMPTY_ROW
    const next = { ...rowsRef.current, [studentId]: { ...cur, ...patch } }
    rowsRef.current = next
    setRows(next)
    dirtyIds.current.add(studentId)
    setStatus('saving')
    if (timerRef.current) window.clearTimeout(timerRef.current)
    timerRef.current = window.setTimeout(() => void persistRef.current(), 1200)
  }

  // 卸载时:清定时器;若仍有未保存改动,做一次「尽力」补存(离开页面也不丢)。
  useEffect(() => {
    const dirty = dirtyIds.current // 同一个 Set(只增删、从不替换)
    return () => {
      if (timerRef.current) window.clearTimeout(timerRef.current)
      if (dirty.size > 0) save.mutate(buildPayload([...dirty]))
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  return (
    <div className="flex flex-col gap-4">
      <div className="bg-muted/40 rounded-md border p-3 text-sm">
        <p className="mb-2 font-medium">Contribution scoring guide</p>
        <ul className="flex flex-col gap-2.5">
          {RUBRIC.map((r) => (
            <li key={r.score}>
              <p className="text-foreground flex items-center gap-2 font-medium">
                <span className={`inline-block size-2.5 shrink-0 rounded-full ${r.dot}`} />
                {r.score} – {r.title}
              </p>
              <p className="text-muted-foreground">
                <span className="text-foreground/80 font-medium">What it looks like:</span>{' '}
                {r.looksLike}
              </p>
              <p className="text-muted-foreground">
                <span className="text-foreground/80 font-medium">Contribution:</span>{' '}
                {r.contribution}
              </p>
            </li>
          ))}
        </ul>
      </div>

      <div className="overflow-x-auto rounded-md border">
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>Student</TableHead>
              <TableHead className="w-40">Contribution</TableHead>
              <TableHead className="hidden sm:table-cell">Notes</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {students.map((s) => {
              const r = rows[s.id] ?? EMPTY_ROW // 名单在挂载后变长(新学员)时不崩溃
              return (
                <TableRow key={s.id}>
                  <TableCell className="font-medium whitespace-normal sm:whitespace-nowrap">
                    {s.full_name}
                    {/* 手机上隐藏 Notes 列、把备注框放到姓名下面(否则输入框被挤得只剩两三个字宽) */}
                    <Input
                      value={r.notes}
                      onChange={(e) => update(s.id, { notes: e.target.value })}
                      placeholder="Notes (optional)"
                      maxLength={200}
                      aria-label={`Notes for ${s.full_name}`}
                      className="mt-2 font-normal sm:hidden"
                    />
                  </TableCell>
                  <TableCell className="align-top sm:align-middle">
                    <Select
                      value={r.contribution === null ? 'none' : String(r.contribution)}
                      onValueChange={(v) =>
                        update(s.id, { contribution: v === 'none' ? null : Number(v) })
                      }
                    >
                      <SelectTrigger className="w-40" aria-label={`Contribution for ${s.full_name}`}>
                        <SelectValue />
                      </SelectTrigger>
                      <SelectContent>
                        <SelectItem value="none">— Not assessed</SelectItem>
                        <SelectItem value="0">0</SelectItem>
                        <SelectItem value="1">1</SelectItem>
                        <SelectItem value="2">2</SelectItem>
                        <SelectItem value="3">3</SelectItem>
                      </SelectContent>
                    </Select>
                  </TableCell>
                  <TableCell className="hidden sm:table-cell">
                    <Input
                      value={r.notes}
                      onChange={(e) => update(s.id, { notes: e.target.value })}
                      placeholder="Optional"
                      maxLength={200}
                      title="Max 200 characters"
                      aria-label={`Notes for ${s.full_name}`}
                    />
                  </TableCell>
                </TableRow>
              )
            })}
          </TableBody>
        </Table>
      </div>

      <div className="flex items-center justify-end gap-3">
        <span className="text-xs">
          {status === 'saving' && <span className="text-muted-foreground">Saving…</span>}
          {status === 'saved' && <span className="text-muted-foreground">All changes saved ✓</span>}
          {status === 'error' && (
            <span className="text-destructive">Couldn’t save — try “Save now”</span>
          )}
        </span>
        <Button
          variant="secondary"
          onClick={() => {
            // 「Save now」也重试上次失败的改动
            if (status === 'error' || dirtyIds.current.size > 0) void persist()
          }}
          disabled={save.isPending}
        >
          {save.isPending ? 'Saving…' : 'Save now'}
        </Button>
      </div>
    </div>
  )
}
