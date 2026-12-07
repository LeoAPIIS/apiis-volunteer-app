import { Link } from 'react-router-dom'
import { Video } from 'lucide-react'
import { useAuth } from '@/lib/auth'
import { useMyGroups } from '@/hooks/use-groups'
import { safeHttpUrl } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'

export function DashboardPage() {
  const { user, profile } = useAuth()
  const { data: groups, isLoading, isError } = useMyGroups(user?.id)

  return (
    <div className="flex flex-col gap-6">
      <div>
        <h1 className="text-2xl font-semibold tracking-tight">Volunteer Dashboard</h1>
        <p className="text-muted-foreground mt-1 text-sm">
          Welcome, {profile?.full_name}. Select a group to record attendance.
        </p>
      </div>

      {isLoading ? (
        <p className="text-muted-foreground text-sm">Loading your groups…</p>
      ) : isError ? (
        <p className="text-destructive text-sm">Couldn’t load your groups. Please refresh and try again.</p>
      ) : !groups || groups.length === 0 ? (
        <p className="text-muted-foreground text-sm">
          No groups assigned yet. Please contact your administrator.
        </p>
      ) : (
        <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
          {groups.map((g) => (
            <Card
              key={g.id}
              className="border-t-2 border-t-transparent transition-all hover:border-t-brand hover:shadow-md"
            >
              <CardHeader>
                <CardTitle className="flex items-center justify-between gap-2 text-base">
                  <span>{g.name}</span>
                  {g.class_name && (
                    <Badge variant="outline" className="shrink-0 font-normal">
                      {g.class_name}
                    </Badge>
                  )}
                </CardTitle>
                {g.coverage_week && (
                  // 认领的补位组:只负责这一周,过后自动从列表消失
                  <CardDescription>Covering for the week of {g.coverage_week} only</CardDescription>
                )}
              </CardHeader>
              <CardContent className="flex items-center justify-between gap-2">
                {safeHttpUrl(g.zoom_link) ? (
                  <a
                    href={safeHttpUrl(g.zoom_link) ?? undefined}
                    target="_blank"
                    rel="noreferrer"
                    className="text-brand inline-flex items-center gap-1 text-sm hover:underline"
                  >
                    <Video className="size-4" /> Zoom
                  </a>
                ) : (
                  <span />
                )}
                <Button asChild size="sm">
                  <Link to={`/groups/${g.id}`}>Record attendance</Link>
                </Button>
              </CardContent>
            </Card>
          ))}
        </div>
      )}
    </div>
  )
}
