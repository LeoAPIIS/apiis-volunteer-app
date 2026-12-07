import { clsx, type ClassValue } from "clsx"
import { twMerge } from "tailwind-merge"

export function cn(...inputs: ClassValue[]) {
  return twMerge(clsx(inputs))
}

/** 只放行 http(s) 链接(如 Zoom 链接);javascript: 等其它协议一律当作没有链接。 */
export function safeHttpUrl(url: string | null | undefined): string | null {
  const u = url?.trim()
  return u && /^https?:\/\//i.test(u) ? u : null
}
