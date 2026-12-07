import { useState } from 'react'
import { toast } from 'sonner'
import { useQueryClient } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase'
import { mapCsvColumns, parseCsv } from '@/lib/csv'
import { useAllGroups, useClasses } from '@/hooks/use-groups'
import type { GroupWithCohort } from '@/hooks/use-groups'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Textarea } from '@/components/ui/textarea'
import { Checkbox } from '@/components/ui/checkbox'
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card'

interface ImportResult {
  ok: number
  errors: string[]
  summary?: string // 例如 "12 new · 30 moved · 2 dropped · 900 unchanged"
}

function ResultBox({ result, noun }: { result: ImportResult; noun: string }) {
  return (
    <div className="text-sm">
      <p className="font-medium">
        {result.ok} {noun} imported/updated
        {result.errors.length > 0 ? `, ${result.errors.length} note(s)` : ''}.
      </p>
      {result.summary && <p className="text-muted-foreground">{result.summary}</p>}
      {result.errors.length > 0 && (
        <ul className="text-destructive mt-1 max-h-40 list-disc space-y-0.5 overflow-y-auto pl-5">
          {result.errors.map((e, i) => (
            <li key={i}>{e}</li>
          ))}
        </ul>
      )}
    </div>
  )
}

function CsvFileInput({ onText }: { onText: (text: string) => void }) {
  return (
    <Input
      type="file"
      accept=".csv,text/csv,text/plain"
      className="cursor-pointer"
      onChange={async (e) => {
        const file = e.target.files?.[0]
        if (file) onText(await file.text())
        e.target.value = ''
      }}
    />
  )
}

// "5" / "05" / "Group 05" / "group  5" → "group 5"(与库里的组名比较用)
function normGroup(s: string): string {
  const t = s.trim().toLowerCase().replace(/\s+/g, ' ')
  const m = t.match(/^(?:group ?)?(\d+)$/)
  return m ? `group ${Number(m[1])}` : t
}

// 表头缺列时给出可读的报错(否则整列会被当成空白,例如 Group 列没识别 → 全班被当成 drop)
function missingColumnsError(missing: string[]): string {
  return `Missing column(s) in the header row: ${missing.join(', ')}. Expected headers like Name, Class, Group, Email.`
}

/** 超管导入前比对用:库里所有学员的 email → 当前组 / 班级(分页取全,避免 1000 行截断)。 */
async function fetchExistingStudents(): Promise<
  Map<string, { group_id: string | null; cohort_id: string | null; full_name: string }>
> {
  const out = new Map<string, { group_id: string | null; cohort_id: string | null; full_name: string }>()
  const PAGE = 1000
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase
      .from('students')
      .select('email, full_name, group_id, groups(cohort_id)')
      .order('id')
      .range(from, from + PAGE - 1)
    if (error) throw error
    const rows = (data ?? []) as unknown as {
      email: string | null
      full_name: string
      group_id: string | null
      groups: { cohort_id: string } | null
    }[]
    for (const r of rows) {
      if (r.email)
        out.set(r.email.toLowerCase(), {
          group_id: r.group_id,
          cohort_id: r.groups?.cohort_id ?? null,
          full_name: r.full_name,
        })
    }
    if (rows.length < PAGE) break
  }
  return out
}

function listPreview(names: string[], max = 10): string {
  const head = names.slice(0, max).map((n) => `  - ${n}`).join('\n')
  return names.length > max ? `${head}\n  …and ${names.length - max} more` : head
}

function resolveClassId(classes: { id: string; name: string }[], cell: string): string | null {
  const t = cell.toLowerCase().trim()
  const exact = classes.find((c) => c.name.toLowerCase() === t)
  if (exact) return exact.id
  const contains = classes.filter((c) => c.name.toLowerCase().includes(t))
  return contains.length === 1 ? contains[0].id : null
}

function resolveGroupId(
  classes: { id: string; name: string }[],
  groups: GroupWithCohort[],
  classCell: string,
  groupCell: string,
): string | null {
  const cid = resolveClassId(classes, classCell)
  if (!cid) return null
  const want = normGroup(groupCell)
  return groups.find((g) => g.cohort_id === cid && g.name.toLowerCase() === want)?.id ?? null
}

export function ImportStudents() {
  const qc = useQueryClient()
  const classesQ = useClasses()
  const groupsQ = useAllGroups()
  const [csv, setCsv] = useState('')
  const [busy, setBusy] = useState(false)
  const [result, setResult] = useState<ImportResult | null>(null)

  const classes = classesQ.data ?? []
  const groups = groupsQ.data ?? []

  async function run() {
    const { body: rows, get, missing } = mapCsvColumns(parseCsv(csv), {
      name: 0,
      class: 1,
      group: 2,
      email: 3,
    })
    if (rows.length === 0) {
      toast.error('Nothing to import')
      return
    }
    // 表头必须四列齐全:否则缺的那列会被当成空白(Group 列没识别 → 整份名单都会被当成 drop)
    if (missing.length > 0) {
      toast.error('Import stopped — check the header row')
      setResult({ ok: 0, errors: [missingColumnsError(missing)] })
      return
    }

    setBusy(true)
    setResult(null)
    try {
      // 1) 逐行解析(此时还不写库)
      type Planned = { name: string; email: string; cid: string | null; want: string | null }
      const errors: string[] = []
      const planned = new Map<string, Planned>()
      for (const row of rows) {
        const name = get(row, 'name').trim()
        const email = get(row, 'email').toLowerCase().trim()
        const classCell = get(row, 'class')
        const groupCell = get(row, 'group').trim()
        if (!name) {
          errors.push(`(missing name)${email ? ` <${email}>` : ''} — row skipped`)
          continue
        }
        if (!email) {
          errors.push(`${name}: missing email — row skipped`)
          continue
        }
        if (planned.has(email)) errors.push(`${name} <${email}>: email appears twice — the last row wins`)
        if (!groupCell) {
          planned.set(email, { name, email, cid: null, want: null }) // 留空 = drop
          continue
        }
        const cid = resolveClassId(classes, classCell)
        if (!cid) {
          errors.push(`${name} <${email}>: unknown class "${classCell}" — row skipped`)
          continue
        }
        planned.set(email, { name, email, cid, want: normGroup(groupCell) })
      }

      // 2) 与库里现有学员比对:新建 / 换组 / 跨班 / drop / 不变
      const existing = await fetchExistingStudents()
      const dropNames: string[] = []
      const crossClass: string[] = []
      for (const p of planned.values()) {
        const ex = existing.get(p.email)
        if (!p.want) {
          if (!ex) {
            errors.push(`${p.name} <${p.email}>: new student with no group — row skipped`)
            planned.delete(p.email)
          } else if (ex.group_id) dropNames.push(p.name)
          continue
        }
        if (ex?.cohort_id && ex.cohort_id !== p.cid) {
          const from = classes.find((c) => c.id === ex.cohort_id)?.name ?? 'another class'
          const to = classes.find((c) => c.id === p.cid)?.name ?? '?'
          crossClass.push(`${p.name} (${from} → ${to})`)
        }
      }

      // 3) 该班还不存在(或被隐藏)的「Group N」→ 自动建组 / 重新启用
      const toCreate = new Map<
        string,
        { cohort_id: string; name: string; meeting_day: string | null; is_active: true }
      >()
      for (const p of planned.values()) {
        const m = p.want?.match(/^group (\d+)$/)
        if (!p.cid || !m) continue
        if (groups.some((g) => g.cohort_id === p.cid && g.name.toLowerCase() === p.want)) continue
        const clsName = classes.find((c) => c.id === p.cid)?.name ?? ''
        const day =
          clsName.match(/\b(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\b/i)?.[1] ?? null
        toCreate.set(`${p.cid}|${m[1]}`, {
          cohort_id: p.cid,
          name: `Group ${Number(m[1])}`,
          meeting_day: day,
          is_active: true,
        })
      }

      // 4) 一次确认:要建的组 + 会被 drop 的人 + 跨班转移的人
      const notes: string[] = []
      if (toCreate.size > 0) {
        const perClass = new Map<string, number[]>()
        for (const g of toCreate.values()) {
          const cls = classes.find((c) => c.id === g.cohort_id)?.name ?? '?'
          perClass.set(cls, [...(perClass.get(cls) ?? []), Number(g.name.slice(6))])
        }
        notes.push(
          'These groups will be created (or re-enabled if hidden):\n' +
            [...perClass.entries()]
              .map(([cls, nums]) => `  • ${cls}: Group ${nums.sort((a, b) => a - b).join(', ')}`)
              .join('\n'),
        )
      }
      if (dropNames.length > 0)
        notes.push(
          `${dropNames.length} student(s) will be marked as DROPPED (removed from their group; their past attendance is kept):\n${listPreview(dropNames)}`,
        )
      if (crossClass.length > 0)
        notes.push(
          `${crossClass.length} existing student(s) will MOVE to a different class (same email):\n${listPreview(crossClass)}`,
        )
      if (notes.length > 0 && !window.confirm(`${notes.join('\n\n')}\n\nContinue?`)) return

      let allGroups = groups
      if (toCreate.size > 0) {
        const { data, error } = await supabase
          .from('groups')
          .upsert([...toCreate.values()], { onConflict: 'cohort_id,name' })
          .select('*, cohort:cohorts(name, is_active)')
        if (error) throw new Error(`Failed to create groups: ${error.message}`)
        allGroups = [...groups, ...((data ?? []) as GroupWithCohort[])]
        void qc.invalidateQueries({ queryKey: ['all-groups'] })
      }

      // 5) 解析出 group_id 并写入
      let created = 0
      let moved = 0
      let unchanged = 0
      const toUpsert: { group_id: string | null; full_name: string; email: string }[] = []
      for (const p of planned.values()) {
        const ex = existing.get(p.email)
        let gid: string | null = null
        if (p.want) {
          gid =
            allGroups.find((g) => g.cohort_id === p.cid && g.name.toLowerCase() === p.want)?.id ?? null
          if (!gid) {
            errors.push(`${p.name} <${p.email}>: unknown group "${p.want}" — row skipped`)
            continue
          }
        }
        if (!ex) created++
        else if (gid && ex.group_id !== gid) moved++
        else if (gid) unchanged++ // gid 为空 = drop(已计入 dropNames)
        toUpsert.push({ group_id: gid, full_name: p.name, email: p.email })
      }
      if (toUpsert.length > 0) {
        const { error } = await supabase.from('students').upsert(toUpsert, { onConflict: 'email' })
        if (error) throw new Error(error.message)
        void qc.invalidateQueries({ queryKey: ['students'] })
        void qc.invalidateQueries({ queryKey: ['attendance-report'] })
      }
      const summary = `${created} new · ${moved} moved to another group · ${dropNames.length} dropped · ${unchanged} unchanged`
      setResult({ ok: toUpsert.length, errors, summary })
      if (toUpsert.length > 0) toast.success(`Imported / updated ${toUpsert.length} student(s)`)
    } catch (e) {
      toast.error('Import failed')
      setResult({ ok: 0, errors: [(e as Error).message] })
    } finally {
      setBusy(false)
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-base">Import students</CardTitle>
      </CardHeader>
      <CardContent className="flex flex-col gap-3">
        <p className="text-muted-foreground text-sm">
          One row per student: <code>Name, Class, Group, Email</code> (keep a header row — columns are
          matched by name, so order doesn&apos;t matter). <b>Email is required</b> and is the unique
          key — re-importing the same email updates that student. Class can be the full name or a
          unique part (e.g. <code>8P</code>); Group can be <code>Group 5</code> or <code>5</code> — groups that
          don&apos;t exist yet in that class are created (you&apos;ll be asked to confirm). Leave
          Group <b>blank</b> to mark a student as dropped — they leave their group, but their past
          attendance is kept and still shows in reports.
        </p>
        {classes.length > 0 && (
          <p className="text-muted-foreground text-xs">
            Classes: {classes.map((c) => c.name).join(' · ')}
          </p>
        )}
        <div className="flex flex-col gap-1">
          <Label>Upload a CSV file (or paste below)</Label>
          <CsvFileInput onText={setCsv} />
        </div>
        <Textarea
          rows={7}
          placeholder={'Name, Class, Group, Email\nAlice Wong, MMin 8P Monday Morning, 1, alice@example.com\nBob Lee, 8LA, 12, bob@example.com'}
          value={csv}
          onChange={(e) => setCsv(e.target.value)}
          className="font-mono text-xs"
        />
        <div className="flex justify-end">
          <Button onClick={() => void run()} disabled={busy || !csv.trim()}>
            {busy ? 'Importing…' : 'Import students'}
          </Button>
        </div>
        {result && <ResultBox result={result} noun="student(s)" />}
      </CardContent>
    </Card>
  )
}

export function ImportVolunteers() {
  const qc = useQueryClient()
  const classesQ = useClasses()
  const groupsQ = useAllGroups()
  const [csv, setCsv] = useState('')
  const [busy, setBusy] = useState(false)
  const [progress, setProgress] = useState<{ done: number; total: number } | null>(null)
  const [result, setResult] = useState<ImportResult | null>(null)
  const [replaceRoster, setReplaceRoster] = useState(false)

  const classes = classesQ.data ?? []
  const groups = groupsQ.data ?? []

  async function run() {
    const { body: rows, get, missing, headerWidth } = mapCsvColumns(parseCsv(csv), {
      name: 0,
      email: 1,
      class: 2,
      group: 3,
    })
    if (rows.length === 0) {
      toast.error('Nothing to import')
      return
    }
    // Name/Email 必须有;Class 与 Group 要么都有(导入分配),要么都没有(只建 / 更新账号)
    const lacksAssignCols = missing.includes('class') || missing.includes('group')
    const hardMissing = missing.filter((f) => f === 'name' || f === 'email')
    if (hardMissing.length > 0 || (lacksAssignCols && missing.length === 1)) {
      toast.error('Import stopped — check the header row')
      setResult({ ok: 0, errors: [missingColumnsError(missing)] })
      return
    }

    // 先按 email 聚合:累计该志愿者在文件里出现的所有组(去重、保持顺序)。
    // 一行多组("17,18")或同一志愿者多行,都会被合并成一份完整名单。
    // partial = 有组号没解析出来 → 这个人不做「清理旧分配」,以免写错一个组号就删掉原有分配。
    type Entry = { name: string; groupIds: string[]; partial: boolean }
    const byEmail = new Map<string, Entry>()
    const errors: string[] = []
    for (const row of rows) {
      const name = get(row, 'name').trim()
      const email = get(row, 'email').trim().toLowerCase()
      const classCell = get(row, 'class')
      const groupCell = get(row, 'group')
      if (!email) {
        errors.push(`${name || '(no name)'}: missing email — skipped`)
        continue
      }
      if (!name) {
        errors.push(`<${email}>: missing name — skipped`)
        continue
      }
      // 粘贴时 17,18 没加引号 → 多出一列,18 会被悄悄丢掉:整行拒绝
      if (headerWidth !== null && row.length > headerWidth) {
        errors.push(
          `${name} <${email}>: this row has more columns than the header — put several groups in quotes, e.g. "17,18" — skipped`,
        )
        byEmail.delete(email)
        continue
      }
      const entry = byEmail.get(email) ?? { name, groupIds: [], partial: false }
      if (classCell && groupCell) {
        for (const tok of groupCell
          .split(/[,;/]+/)
          .map((t) => t.trim())
          .filter(Boolean)) {
          const gid = resolveGroupId(classes, groups, classCell, tok)
          if (!gid) {
            errors.push(`${name}: class/group "${classCell} / ${tok}" not found — their other groups are kept`)
            entry.partial = true
          } else if (!entry.groupIds.includes(gid)) entry.groupIds.push(gid)
        }
      }
      byEmail.set(email, entry)
    }

    // 可选:替换这些班级的名单 —— 先算出会被移出的人,导入前一次确认
    const fileCohorts = new Set(
      [...byEmail.values()]
        .flatMap((e) => e.groupIds)
        .map((gid) => groups.find((g) => g.id === gid)?.cohort_id)
        .filter((c): c is string => !!c),
    )
    let staleAssignmentIds: string[] = []
    if (replaceRoster && fileCohorts.size > 0) {
      const [{ data: acts, error: aErr }, { data: asg, error: sErr }] = await Promise.all([
        supabase.rpc('admin_volunteer_activity'),
        supabase.from('assignments').select('id, group_id, volunteer_id').is('coverage_week', null),
      ])
      if (aErr || sErr) {
        toast.error(`Failed: ${(aErr ?? sErr)?.message}`)
        return
      }
      const emailOf = new Map(
        ((acts ?? []) as { volunteer_id: string; email: string | null }[]).map((v) => [
          v.volunteer_id,
          (v.email ?? '').toLowerCase(),
        ]),
      )
      const groupCohort = new Map(groups.map((g) => [g.id, g.cohort_id]))
      const stale = ((asg ?? []) as { id: string; group_id: string; volunteer_id: string }[]).filter(
        (a) =>
          fileCohorts.has(groupCohort.get(a.group_id) ?? '') &&
          !byEmail.has(emailOf.get(a.volunteer_id) ?? ''),
      )
      staleAssignmentIds = stale.map((a) => a.id)
      const clsNames = [...fileCohorts].map((c) => classes.find((x) => x.id === c)?.name ?? c).join(', ')
      if (
        stale.length > 0 &&
        !window.confirm(
          `Replace roster for: ${clsNames}\n\n${stale.length} assignment(s) of volunteers who are NOT in this file will be removed from these classes. Continue?`,
        )
      )
        return
    }

    setBusy(true)
    setResult(null)
    const entries = [...byEmail.entries()]
    setProgress({ done: 0, total: entries.length })
    let ok = 0
    try {
      for (let i = 0; i < entries.length; i++) {
        const [email, { name, groupIds, partial }] = entries[i]
        const { data: uid, error } = await supabase.rpc('admin_import_volunteer', {
          p_email: email,
          p_full_name: name,
          p_phone: null,
          p_password: '123456', // 仅用于「新账号」的初始密码；已存在的用户 RPC 不会改其密码
          p_group_id: groupIds[0] ?? null,
        })
        if (error) {
          errors.push(`${email}: ${error.message}`)
        } else {
          ok++
          // 名单里的组一律写成「正式名单」(source=import、非补位):
          // 若此前是管理员手动指派(manual,每周三自动清除)或补位行,导入后转正,不会再被清掉。
          if (uid && groupIds.length > 0) {
            const rowsToUpsert = groupIds.map((gid) => ({
              group_id: gid,
              volunteer_id: uid as string,
              source: 'import' as const,
              coverage_week: null,
            }))
            const { error: aErr } = await supabase
              .from('assignments')
              .upsert(rowsToUpsert, { onConflict: 'group_id,volunteer_id' })
            if (aErr) errors.push(`${email}: groups — ${aErr.message}`)
          }
          // 幂等(按班级):只清理该志愿者「在本次导入涉及的班级内、且不在本次名单里」的旧永久分配。
          // 例如导入他在 8P 的组,不会动他在 7L 等其它班级的组;补位(coverage)分配也不受影响。
          if (uid && groupIds.length > 0 && !partial) {
            const importedSet = new Set(groupIds)
            const targetCohorts = new Set(
              groupIds
                .map((gid) => groups.find((g) => g.id === gid)?.cohort_id)
                .filter((c): c is string => !!c),
            )
            const stale = groups
              .filter((g) => targetCohorts.has(g.cohort_id) && !importedSet.has(g.id))
              .map((g) => g.id)
            if (stale.length > 0) {
              const { error: dErr } = await supabase
                .from('assignments')
                .delete()
                .eq('volunteer_id', uid as string)
                .is('coverage_week', null)
                .in('group_id', stale)
              if (dErr) errors.push(`${email}: cleanup old groups — ${dErr.message}`)
            }
          }
        }
        setProgress({ done: i + 1, total: entries.length })
      }
      // 替换名单:移出不在文件里的人(仅限文件涉及的班级、仅永久分配)
      for (let i = 0; i < staleAssignmentIds.length; i += 200) {
        const { error: rErr } = await supabase
          .from('assignments')
          .delete()
          .in('id', staleAssignmentIds.slice(i, i + 200))
        if (rErr) errors.push(`remove volunteers not in the file — ${rErr.message}`)
      }
    } finally {
      setBusy(false)
    }
    const summary =
      replaceRoster && fileCohorts.size > 0
        ? `${staleAssignmentIds.length} assignment(s) of volunteers not in the file were removed.`
        : undefined
    setResult({ ok, errors, summary })
    if (ok > 0 || staleAssignmentIds.length > 0) {
      void qc.invalidateQueries({ queryKey: ['all-users'] })
      void qc.invalidateQueries({ queryKey: ['volunteer-activity'] })
      void qc.invalidateQueries({ queryKey: ['assignments'] })
      toast.success(`Imported / updated ${ok} volunteer(s)`)
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-base">Import volunteers</CardTitle>
      </CardHeader>
      <CardContent className="flex flex-col gap-3">
        <p className="text-muted-foreground text-sm">
          One row per volunteer: <code>Name, Email, Class, Group</code> (keep a header row — columns are
          matched by name). A volunteer can have <b>several groups</b> in one cell — write{' '}
          <code>&quot;17,18&quot;</code> (quoted) or <code>17;18</code>. New accounts are created with
          initial password <code>123456</code>; existing volunteers are only updated (their password
          isn&apos;t changed). <b>Re-importing updates that volunteer&apos;s groups only for the classes
          in the file</b> — their groups in other classes are left untouched. Groups listed here become
          permanent roster assignments (an admin&apos;s temporary assignment is converted).
        </p>
        <div className="flex items-start gap-2">
          <Checkbox
            id="replace-roster"
            checked={replaceRoster}
            onCheckedChange={(v) => setReplaceRoster(v === true)}
            className="mt-0.5"
          />
          <Label htmlFor="replace-roster" className="text-sm leading-snug font-normal">
            Replace the roster of the classes in this file — also <b>remove volunteers who are not in
            this file</b> from those classes (other classes are not touched; you&apos;ll see the count
            and confirm first).
          </Label>
        </div>
        <div className="flex flex-col gap-1">
          <Label>Upload a CSV file (or paste below)</Label>
          <CsvFileInput onText={setCsv} />
        </div>
        <Textarea
          rows={7}
          placeholder={'Name, Email, Class, Group\nAlice Wong, alice@example.com, MMin 8P Monday Morning, 1\nBob Lee, bob@example.com, MMin 8LA Tuesday Night, 12'}
          value={csv}
          onChange={(e) => setCsv(e.target.value)}
          className="font-mono text-xs"
        />
        <div className="flex items-center justify-end gap-3">
          {busy && progress && (
            <span className="text-muted-foreground text-sm">
              {progress.done}/{progress.total}…
            </span>
          )}
          <Button onClick={() => void run()} disabled={busy || !csv.trim()}>
            {busy ? 'Creating…' : 'Import volunteers'}
          </Button>
        </div>
        {result && <ResultBox result={result} noun="volunteer(s)" />}
      </CardContent>
    </Card>
  )
}

