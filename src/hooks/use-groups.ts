import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { supabase } from '@/lib/supabase'
import type { Group } from '@/types'

export type GroupWithCohort = Group & { cohort: { name: string; is_active?: boolean } | null }

export interface ClassRow {
  id: string
  name: string
  is_active: boolean
}

/** 班级列表（cohorts 表）。默认只含在读班级;includeArchived 时含已毕业(归档)班级,供查看历史记录。 */
export function useClasses(opts: { includeArchived?: boolean } = {}) {
  const all = !!opts.includeArchived
  return useQuery({
    queryKey: ['classes', all],
    queryFn: async () => {
      const base = supabase.from('cohorts').select('id, name, is_active')
      const { data, error } = await (all ? base : base.eq('is_active', true)).order('name')
      if (error) throw error
      return (data ?? []) as ClassRow[]
    },
  })
}

/** 志愿者：自己被分配的小组（含所属班级名）。coverage_week 非空 = 只补这一周的临时组(认领补位而来)。 */
export function useMyGroups(volunteerId: string | undefined) {
  return useQuery({
    queryKey: ['my-groups', volunteerId],
    enabled: !!volunteerId,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('assignments')
        .select('coverage_week, group:groups(*, cohorts(name))')
        .eq('volunteer_id', volunteerId as string)
      if (error) throw error
      const rows = (data ?? []) as unknown as {
        coverage_week: string | null
        group: (Group & { cohorts: { name: string } | null }) | null
      }[]
      return rows
        .filter((r) => !!r.group)
        .map((r) => {
          const g = r.group as Group & { cohorts: { name: string } | null }
          return {
            id: g.id,
            cohort_id: g.cohort_id,
            name: g.name,
            zoom_link: g.zoom_link,
            meeting_day: g.meeting_day,
            created_at: g.created_at,
            class_name: g.cohorts?.name ?? '',
            coverage_week: r.coverage_week ?? null,
          }
        })
        .sort(
          (a, b) =>
            a.class_name.localeCompare(b.class_name) ||
            a.name.localeCompare(b.name, undefined, { numeric: true }),
        )
    },
  })
}

/** 管理员：全部小组（含 cohort/class 名）。默认只含在读班级里未隐藏的组;includeArchived 时含已归档班级与隐藏组。 */
export function useAllGroups(opts: { includeArchived?: boolean } = {}) {
  const all = !!opts.includeArchived
  return useQuery({
    queryKey: ['all-groups', all],
    queryFn: async () => {
      const base = supabase.from('groups').select('*, cohort:cohorts!inner(name, is_active)')
      const { data, error } = await (all ? base : base.eq('cohort.is_active', true).eq('is_active', true))
      if (error) throw error
      // 按「班级名 → 组号(数值)」排序，避免字典序的 Group 1,10,11,2…
      const rows = (data ?? []) as GroupWithCohort[]
      rows.sort(
        (a, b) =>
          (a.cohort?.name ?? '').localeCompare(b.cohort?.name ?? '') ||
          a.name.localeCompare(b.name, undefined, { numeric: true }),
      )
      return rows
    },
  })
}

/** 单个小组（含 cohort/class 名）。 */
export function useGroup(groupId: string | undefined) {
  return useQuery({
    queryKey: ['group', groupId],
    enabled: !!groupId,
    queryFn: async () => {
      const { data, error } = await supabase
        .from('groups')
        .select('*, cohort:cohorts(name)')
        .eq('id', groupId as string)
        .single()
      if (error) throw error
      return data as GroupWithCohort
    },
  })
}

/** 志愿者考勤页用：只含 id + 姓名。经 get_group_students RPC 读取，email 不出库到志愿者端。 */
export interface GroupStudent {
  id: string
  full_name: string
}

/** 某小组的学员名单（id + 姓名，不含 email）。 */
export function useStudents(groupId: string | undefined) {
  return useQuery({
    queryKey: ['students', groupId],
    enabled: !!groupId,
    queryFn: async () => {
      const { data, error } = await supabase.rpc('get_group_students', { p_group_id: groupId })
      if (error) throw error
      return (data ?? []) as GroupStudent[]
    },
  })
}

/** 删除学生（管理员；RLS 允许）。会级联删除其出勤记录。 */
export function useDeleteStudent() {
  const qc = useQueryClient()
  return useMutation({
    mutationFn: async (id: string) => {
      const { error } = await supabase.from('students').delete().eq('id', id)
      if (error) throw error
    },
    onSuccess: () => {
      void qc.invalidateQueries({ queryKey: ['students'] })
      void qc.invalidateQueries({ queryKey: ['attendance-report'] })
    },
  })
}
