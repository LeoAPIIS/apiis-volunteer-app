import { toast } from 'sonner'
import { useMyAvailability, useSessionCurricula, useSetAvailability } from '@/hooks/use-scheduling'
import { useMyGroups } from '@/hooks/use-groups'
import { curriculumForClass } from '@/lib/calendar'
import { availabilityDeadline, formatDeadline, isPast } from '@/lib/deadlines'
import { Button } from '@/components/ui/button'

/** 下周上课确认（通知里的 weekly_check）：「来不了才回复」——不回复 = 能来。逐组可改，截止前随时改回。 */
export function AvailabilityActions({ volunteerId, week }: { volunteerId: string; week: string }) {
  const { data: groups } = useMyGroups(volunteerId)
  const { data: avail } = useMyAvailability(volunteerId, week)
  const { data: curricula, isError: sessionsFailed } = useSessionCurricula(week)
  const setAvail = useSetAvailability(volunteerId, week)
  const deadline = availabilityDeadline(week) // 周六 12:00(UTC+8)
  const closed = isPast(deadline)

  const byGroup = new Map((avail ?? []).map((a) => [a.group_id, a.is_available]))

  function set(groupId: string, available: boolean) {
    setAvail.mutate(
      { groupId, isAvailable: available },
      {
        onSuccess: () =>
          toast.success(available ? 'Saved — you’re available' : 'Got it — we’ll look for someone to cover'),
        onError: (e) => toast.error(`Failed: ${(e as Error).message}`),
      },
    )
  }

  if (!curricula && !sessionsFailed) return null
  // 只列常驻组（补位组只补那一周），且该组的课程这周确实有课（一门放假时不问它的组）
  const list = (groups ?? []).filter((g) => {
    if (g.coverage_week) return false
    if (!curricula) return true // 课表查不到时不隐藏，宁可多列
    const cur = curriculumForClass(g.class_name)
    return cur !== null && curricula.has(cur)
  })
  if (list.length === 0) return null

  return (
    <div className="mt-2 flex flex-col gap-2">
      {list.map((g) => {
        const cant = byGroup.get(g.id) === false
        return (
          <div key={g.id} className="flex flex-wrap items-center gap-2">
            <span className="text-sm font-medium">{g.name}</span>
            <span className="text-muted-foreground text-xs">{g.class_name}</span>
            <Button
              variant={cant ? 'outline' : 'default'}
              size="sm"
              disabled={setAvail.isPending || closed}
              onClick={() => set(g.id, true)}
            >
              I can make it
            </Button>
            <Button
              variant={cant ? 'destructive' : 'outline'}
              size="sm"
              disabled={setAvail.isPending || closed}
              onClick={() => set(g.id, false)}
            >
              Can’t make it
            </Button>
            <span className={cant ? 'text-destructive text-xs' : 'text-muted-foreground text-xs'}>
              {cant ? 'Not available — we’ll look for cover' : 'Available'}
            </span>
          </div>
        )
      })}
      <span className="text-muted-foreground text-xs">
        {closed
          ? `Closed — changes were due ${formatDeadline(deadline)}. If your plans change, please contact an admin.`
          : `No reply needed if you can make it. If you can’t, tap “Can’t make it” by ${formatDeadline(deadline)}.`}
      </span>
    </div>
  )
}
