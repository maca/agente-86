import { randomBytes } from "node:crypto";

export const DOWNLOAD_TICKET_TTL_MS = 60_000;
export const MAX_DOWNLOAD_ID_CHARS = 1024;
const DEFAULT_MAX_TICKETS = 64;
const DEFAULT_MAX_TICKETS_PER_LOGIN = 8;
const TICKET_PATTERN = /^[A-Za-z0-9_-]{43}$/;

export interface DownloadTicketOptions {
  ttlMs?: number;
  maxTickets?: number;
  maxTicketsPerLogin?: number;
  now?: () => number;
}

export interface IssuedDownloadTicket {
  url: string;
  expiresAt: number;
}

export interface DownloadTicketBinding {
  loginToken?: string;
  sessionId: string;
  fileId: string;
}

interface Ticket extends DownloadTicketBinding {
  expiresAt: number;
}

export function validDownloadId(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= MAX_DOWNLOAD_ID_CHARS;
}

export class DownloadTickets {
  private readonly tickets = new Map<string, Ticket>();
  private readonly ttlMs: number;
  private readonly maxTickets: number;
  private readonly maxTicketsPerLogin: number;
  private readonly now: () => number;

  constructor(options: DownloadTicketOptions = {}) {
    this.ttlMs = options.ttlMs ?? DOWNLOAD_TICKET_TTL_MS;
    this.maxTickets = options.maxTickets ?? DEFAULT_MAX_TICKETS;
    this.maxTicketsPerLogin = options.maxTicketsPerLogin ?? DEFAULT_MAX_TICKETS_PER_LOGIN;
    this.now = options.now ?? (() => Date.now());
    if (!(this.ttlMs > 0) || !(this.maxTickets > 0) || !(this.maxTicketsPerLogin > 0)) {
      throw new Error("download ticket limits must be positive");
    }
  }

  get size(): number {
    return this.tickets.size;
  }

  issue(loginToken: string | undefined, sessionId: string, fileId: string): IssuedDownloadTicket | undefined {
    this.prune();
    if (!validDownloadId(sessionId) || !validDownloadId(fileId) || this.tickets.size >= this.maxTickets) return undefined;
    const sameLogin = [...this.tickets.values()].filter((ticket) => ticket.loginToken === loginToken).length;
    if (sameLogin >= this.maxTicketsPerLogin) return undefined;
    let value = randomBytes(32).toString("base64url");
    while (this.tickets.has(value)) value = randomBytes(32).toString("base64url");
    const expiresAt = this.now() + this.ttlMs;
    this.tickets.set(value, { loginToken, sessionId, fileId, expiresAt });
    const query = new URLSearchParams({ ticket: value, session: sessionId, id: fileId });
    return { url: `/api/file/download?${query}`, expiresAt };
  }

  /**
   * Consumption precedes every other check, including the connection checks in
   * FileTransfers. A lost connection therefore requires a fresh ticket rather
   * than making an already-accepted ticket replayable.
   */
  consume(
    value: unknown,
    sessionId: unknown,
    fileId: unknown,
    loginLive: (token: string | undefined) => boolean,
  ): DownloadTicketBinding | undefined {
    if (typeof value !== "string" || !TICKET_PATTERN.test(value)) return undefined;
    const ticket = this.tickets.get(value);
    if (ticket) this.tickets.delete(value);
    if (!ticket || this.now() >= ticket.expiresAt) return undefined;
    if (!validDownloadId(sessionId) || !validDownloadId(fileId)) return undefined;
    if (ticket.sessionId !== sessionId || ticket.fileId !== fileId || !loginLive(ticket.loginToken)) return undefined;
    return { loginToken: ticket.loginToken, sessionId: ticket.sessionId, fileId: ticket.fileId };
  }

  closeStale(stale: (token: string) => boolean): void {
    for (const [value, ticket] of this.tickets) {
      if (ticket.loginToken !== undefined && stale(ticket.loginToken)) this.tickets.delete(value);
    }
  }

  prune(): void {
    const now = this.now();
    for (const [value, ticket] of this.tickets) if (now >= ticket.expiresAt) this.tickets.delete(value);
  }

  close(): void {
    this.tickets.clear();
  }
}
