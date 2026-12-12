"use client";

// AI 助理連接器（MCP）的 OAuth 同意頁。
//
// 流程：助理（Claude / Claude Duet 等）→ Edge Function mcp /authorize → 轉來這頁
//       → 沒登入先去 /login（帶完整 query 回來）→ 店主按「允許」
//       → mcp_oauth_approve 開授權碼 → 導回助理的 redirect_uri?code=…&state=…
//
// 刻意放在 (protected) 外面：那邊的 layout 導去登入時只帶 pathname，query 會整串丟掉。

import { Suspense, useEffect, useState } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import { useAuth } from "@/components/AuthProvider";
import { getSupabase } from "@/lib/supabase";
import { getTenantName } from "@/lib/tenant";
import SpinButton from "@/components/SpinButton";

const PAGE_BG = "#fdf1e6";

export default function OAuthAuthorizePage() {
  return (
    <Suspense fallback={<Shell><p className="text-sm text-stone-500">載入中…</p></Shell>}>
      <Consent />
    </Suspense>
  );
}

function Shell({ children }: { children: React.ReactNode }) {
  return (
    <div className="flex flex-1 items-center justify-center p-6 text-stone-900" style={{ backgroundColor: PAGE_BG }}>
      <div className="w-full max-w-sm space-y-5 rounded-lg border border-stone-200 bg-white p-8 shadow-sm">{children}</div>
    </div>
  );
}

function withParams(base: string, params: Record<string, string | null>): string {
  const u = new URL(base);
  for (const [k, v] of Object.entries(params)) if (v !== null && v !== "") u.searchParams.set(k, v);
  return u.toString();
}

function Consent() {
  const router = useRouter();
  const params = useSearchParams();
  const { session, loading, user, signOut } = useAuth();

  const clientId = params.get("client_id") ?? "";
  const redirectUri = params.get("redirect_uri") ?? "";
  const state = params.get("state");
  const challenge = params.get("code_challenge") ?? "";

  const [clientName, setClientName] = useState<string | null>(null);
  const [redirectOk, setRedirectOk] = useState<boolean | null>(null);
  const [stores, setStores] = useState<string[]>([]);
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (loading || session) return;
    const here = `${window.location.pathname}${window.location.search}`;
    router.replace(`/login?next=${encodeURIComponent(here)}`);
  }, [loading, session, router]);

  useEffect(() => {
    if (!session) return;
    const sb = getSupabase();
    void (async () => {
      const [info, mine] = await Promise.all([
        sb.rpc("mcp_oauth_client_info", { p_client_id: clientId, p_redirect_uri: redirectUri }),
        sb.rpc("mcp_my_connections"),
      ]);
      if (info.error || !info.data) {
        setRedirectOk(false);
      } else {
        setClientName((info.data as { client_name: string }).client_name || "AI 助理");
        setRedirectOk(!!(info.data as { redirect_ok: boolean }).redirect_ok);
      }
      if (!mine.error && mine.data) {
        const d = mine.data as { allowed: boolean; stores: string[] };
        setAllowed(d.allowed);
        setStores(d.stores ?? []);
      } else {
        setAllowed(false);
      }
    })();
  }, [session, clientId, redirectUri]);

  if (loading || !session) {
    return <Shell><p className="text-sm text-stone-500">載入中…</p></Shell>;
  }

  if (redirectOk === false || !challenge) {
    return (
      <Shell>
        <h1 className="text-lg font-semibold">連結無效</h1>
        <p className="text-sm text-stone-600">這個連接要求不完整或已過期。請回到 AI 助理重新按一次「連接」。</p>
      </Shell>
    );
  }

  async function approve() {
    setBusy(true);
    setError(null);
    const { data, error: err } = await getSupabase().rpc("mcp_oauth_approve", {
      p_client_id: clientId,
      p_redirect_uri: redirectUri,
      p_code_challenge: challenge,
    });
    const r = data as { code?: string; error?: string } | null;
    if (err || !r?.code) {
      setBusy(false);
      setError(r?.error === "role_not_allowed" ? "這個帳號的角色不能連接 AI 助理，請洽總部。" : "連接失敗，請回到 AI 助理重試。");
      return;
    }
    window.location.href = withParams(redirectUri, { code: r.code, state });
  }

  function deny() {
    window.location.href = withParams(redirectUri, { error: "access_denied", state });
  }

  let host = "";
  try { host = new URL(redirectUri).host; } catch { /* noop */ }

  return (
    <Shell>
      <div className="space-y-1">
        <h1 className="text-lg font-semibold">連接 AI 助理</h1>
        <p className="text-sm text-stone-600">
          <b>{clientName ?? "…"}</b> 想讀取你在{getTenantName()}的資料。
        </p>
      </div>

      <div className="space-y-2 rounded-md bg-stone-50 p-3 text-sm text-stone-700">
        <div>帳號：{user?.email}</div>
        <div>可看門市：{allowed === null ? "…" : stores.length ? stores.join("、") : "（無）"}</div>
        <div className="text-xs text-stone-500">
          可以查：今日總覽、未取清單、訂單、團購、庫存、互助板、補貨、業績。經你同意後可以做兩件事：把多派的貨發到互助板、用你這家店的 LINE 官方帳號發訊息給客人（每則都有紀錄）。其他資料都不能改，也看不到客人電話。
        </div>
        {host && <div className="text-xs text-stone-500">完成後會回到：{host}</div>}
      </div>

      {allowed === false && (
        <p className="rounded-md bg-red-50 px-3 py-2 text-sm text-red-700">這個帳號的角色不能連接 AI 助理，請洽總部。</p>
      )}
      {error && <p className="rounded-md bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      <div className="flex gap-2">
        <button
          type="button"
          onClick={deny}
          className="flex-1 rounded-md border border-stone-300 px-3 py-2 text-sm text-stone-700 hover:bg-stone-50"
        >
          拒絕
        </button>
        <SpinButton
          type="button"
          onClick={approve}
          disabled={busy || allowed !== true}
          className="flex-1 rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white shadow-sm hover:bg-brand-700 disabled:opacity-50"
        >
          {busy ? "連接中…" : "允許"}
        </SpinButton>
      </div>

      <button type="button" onClick={() => void signOut()} className="text-xs text-stone-500 underline">
        不是這個帳號？換一個登入
      </button>
    </Shell>
  );
}
