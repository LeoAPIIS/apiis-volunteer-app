import { supabase } from '@/lib/supabase'
import { curriculumForClass, weekForDate } from '@/lib/calendar'

export interface ReportStudent {
  id: string
  full_name: string
  email: string
  group_name: string
  class_name: string
}

export interface VolunteerExportRow {
  full_name: string
  email: string
  role: string
  assigned_groups: number
  sessions_recorded: number
  last_active: string | null
  coverage_count: number
}

/** 导出志愿者活跃度为单表 Excel（列与页面表格一致）。返回导出行数。 */
export async function exportVolunteers(
  rows: VolunteerExportRow[],
  fileName = 'volunteers.xlsx',
): Promise<number> {
  const roleLabel = (r: string) =>
    r === 'super_admin' ? 'Super Admin' : r === 'admin' ? 'Admin' : 'Volunteer'

  // 动态导入：xlsx 较大，仅在导出时加载。
  const XLSX = await import('xlsx')
  const aoa: (string | number)[][] = [
    ['Name', 'Email', 'Role', 'Assigned groups', 'Sessions attended', 'Last active', 'Coverage given'],
    ...rows.map((v) => [
      v.full_name,
      v.email ?? '',
      roleLabel(v.role),
      v.assigned_groups,
      v.sessions_recorded,
      v.last_active ?? '',
      v.coverage_count,
    ]),
  ]
  const ws = XLSX.utils.aoa_to_sheet(aoa)
  const wb = XLSX.utils.book_new()
  XLSX.utils.book_append_sheet(wb, ws, 'Volunteers')
  XLSX.writeFile(wb, fileName)
  return rows.length
}

export interface ReportCell {
  score: number | null // contribution 0-3
  note: string // 志愿者备注 / remark
}

export interface ReportData {
  students: ReportStudent[]
  dates: string[] // 排序后的去重上课日期（自动跳过没课的周）
  cells: Record<string, Record<string, ReportCell>>
}

/** 拉取并透视为「学员 × 周」报表（含 Contribution 分数与备注）。传 classId 限定班级，否则全部。 */
export async function fetchReportData(classId?: string): Promise<ReportData> {
  // Supabase 单次最多返回 ~1000 行;大班 / 「全部」会被截断,故用 range() 分页循环取全。
  const PAGE = 1000

  type StudentRow = {
    id: string
    full_name: string
    email: string | null
    groups: { name: string; cohorts: { name: string } | null } | null
  }
  const sData: StudentRow[] = []
  for (let from = 0; ; from += PAGE) {
    const base = supabase
      .from('students')
      .select('id, full_name, email, groups!inner(name, cohort_id, cohorts(name))')
    const { data, error } = await (classId ? base.eq('groups.cohort_id', classId) : base)
      .order('id')
      .range(from, from + PAGE - 1)
    if (error) throw error
    const rows = (data ?? []) as unknown as StudentRow[]
    sData.push(...rows)
    if (rows.length < PAGE) break
  }

  const students: ReportStudent[] = sData.map((rec) => ({
    id: rec.id,
    full_name: rec.full_name,
    email: rec.email ?? '',
    group_name: rec.groups?.name ?? '',
    class_name: rec.groups?.cohorts?.name ?? '',
  }))
  type AttRow = {
    student_id: string
    session_date: string
    contribution: number | null
    notes: string | null
    groups: { cohorts: { name: string } | null } | null
  }
  const records: AttRow[] = []
  for (let from = 0; ; from += PAGE) {
    const base = supabase
      .from('attendance_records')
      .select('student_id, session_date, contribution, notes, groups!inner(cohort_id, cohorts(name))')
    const { data, error } = await (classId ? base.eq('groups.cohort_id', classId) : base)
      .order('id')
      .range(from, from + PAGE - 1)
    if (error) throw error
    const rows = (data ?? []) as unknown as AttRow[]
    records.push(...rows)
    if (rows.length < PAGE) break
  }

  // 不在本班当前名单里、但有本班历史出勤的学员,按出勤记录补回来:
  //  · 被 drop(group_id 为空)→ 组别显示 "Dropped"
  //  · 已调到别的班 → 组别显示 "Moved → 8LB Group 3" 这类说明
  // 班级取其在本数据集中最近一条记录所在班。
  const known = new Set(students.map((s) => s.id))
  const lastClass = new Map<string, { date: string; cls: string }>()
  for (const rec of records) {
    if (known.has(rec.student_id)) continue
    const prev = lastClass.get(rec.student_id)
    if (!prev || rec.session_date > prev.date)
      lastClass.set(rec.student_id, { date: rec.session_date, cls: rec.groups?.cohorts?.name ?? '' })
  }
  const missing = [...lastClass.keys()]
  for (let i = 0; i < missing.length; i += 100) {
    const { data, error } = await supabase
      .from('students')
      .select('id, full_name, email, groups(name, cohorts(name))')
      .in('id', missing.slice(i, i + 100))
    if (error) throw error
    const rows = (data ?? []) as unknown as {
      id: string
      full_name: string
      email: string | null
      groups: { name: string; cohorts: { name: string } | null } | null
    }[]
    for (const s of rows) {
      const now = s.groups
        ? `Moved → ${(s.groups.cohorts?.name ?? '').replace(/^MMin\s+/i, '').split(/\s+/)[0]} ${s.groups.name}`
        : 'Dropped'
      students.push({
        id: s.id,
        full_name: s.full_name,
        email: s.email ?? '',
        group_name: now,
        class_name: lastClass.get(s.id)?.cls ?? '',
      })
    }
  }

  students.sort(
    (a, b) =>
      a.class_name.localeCompare(b.class_name) ||
      a.group_name.localeCompare(b.group_name, undefined, { numeric: true }) ||
      a.full_name.localeCompare(b.full_name),
  )

  const dateSet = new Set<string>()
  const cells: ReportData['cells'] = {}
  for (const rec of records) {
    dateSet.add(rec.session_date)
    const note = rec.notes ?? ''
    const score = rec.contribution ?? null
    if (score !== null || note.trim() !== '') {
      cells[rec.student_id] ??= {}
      cells[rec.student_id][rec.session_date] = { score, note }
    }
  }
  return { students, dates: Array.from(dateSet).sort(), cells }
}

/** 导出 Excel：学员 × 周（Wk N）矩阵；每周占 Score / Remark 两列。返回学员数。 */
export async function exportStudentMatrix(opts: { classId?: string; fileName?: string }): Promise<number> {
  const { students, cells } = await fetchReportData(opts.classId)

  // 把日期按各自课程映射成周列，只保留有数据的周。
  interface Col {
    key: string
    label: string
    sort: number
  }
  const colMap = new Map<string, Col>()
  const cellByStudent: Record<string, Record<string, ReportCell>> = {}
  for (const s of students) {
    const cur = curriculumForClass(s.class_name)
    const dest: Record<string, ReportCell> = {}
    for (const [dateISO, cell] of Object.entries(cells[s.id] ?? {})) {
      const wk = cur ? weekForDate(cur, dateISO) : null
      const col: Col =
        wk !== null
          ? { key: `w${wk}`, label: `Wk ${wk}`, sort: wk }
          : { key: `d${dateISO}`, label: dateISO, sort: 1000 + (Date.parse(dateISO) || 0) / 8.64e7 }
      colMap.set(col.key, col)
      dest[col.key] = cell
    }
    cellByStudent[s.id] = dest
  }
  const cols = [...colMap.values()].sort((a, b) => a.sort - b.sort)

  // 动态导入：xlsx 较大，仅在导出时加载。
  const XLSX = await import('xlsx')

  // 两行表头：每个周占两列（Score / Remark），周作为合并的上层标题。
  const top: (string | number)[] = ['Class', 'Group', 'Student', 'Email']
  const sub: (string | number)[] = ['', '', '', '']
  for (const c of cols) {
    top.push(c.label, '')
    sub.push('Score', 'Remark')
  }
  const aoa: (string | number)[][] = [top, sub]
  for (const s of students) {
    const row: (string | number)[] = [s.class_name, s.group_name, s.full_name, s.email]
    for (const c of cols) {
      const cell = cellByStudent[s.id]?.[c.key]
      row.push(cell && cell.score !== null ? cell.score : '', cell?.note ?? '')
    }
    aoa.push(row)
  }

  const ws = XLSX.utils.aoa_to_sheet(aoa)
  const merges: { s: { r: number; c: number }; e: { r: number; c: number } }[] = []
  for (let c = 0; c < 4; c++) merges.push({ s: { r: 0, c }, e: { r: 1, c } }) // Class/Group/Student/Email 竖向合并
  for (let i = 0; i < cols.length; i++) {
    const c = 4 + i * 2
    merges.push({ s: { r: 0, c }, e: { r: 0, c: c + 1 } }) // 周横跨 Score+Remark 两列
  }
  ws['!merges'] = merges

  const wb = XLSX.utils.book_new()
  XLSX.utils.book_append_sheet(wb, ws, 'Report')
  XLSX.writeFile(wb, opts.fileName ?? 'students-report.xlsx')
  return students.length
}
