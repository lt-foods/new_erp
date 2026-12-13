"use client";

// AI 助理連接：店主把 ERP 接到 Claude（含 Claude Duet）/ Meta Muse 等助理。
//   - Claude：貼連接器網址，助理會跳回 /oauth/authorize 讓店主登入、按允許（不用金鑰）。
//   - 只收金鑰的助理（Muse 自訂連接器）：這頁產生金鑰，原文只顯示一次。
// 已連線的助理 / 金鑰都列在下面，可以隨時中斷。全部只讀，DB 見 20261212000000_mcp_connector.sql。

import { useCallback, useEffect, useState } from "react";
import StaffPushToggle from "@/components/StaffPushToggle";
import { getSupabase } from "@/lib/supabase";
import SpinButton from "@/components/SpinButton";

const CONNECTOR_URL = `${(process.env.NEXT_PUBLIC_SUPABASE_URL ?? "").replace(/\/+$/, "")}/functions/v1/mcp`;

type Conn = {
  id: number;
  kind: "oauth" | "key";
  label: string;
  key_hint: string | null;
  created_at: string;
  last_used_at: string | null;
  agent_name?: string | null;
  has_model?: boolean;
};

const MODEL_MAX = 15 * 1024 * 1024;

/** 助理的 3D 人物模型（.glb）：檢查檔頭 → 存到 ai-office-avatars/<grant>/<sha256>.glb → 記到這個連線上 */
async function uploadModel(grantId: number, file: File): Promise<string | null> {
  if (file.size > MODEL_MAX) return "檔案太大（上限 15MB）。";
  const buf = await file.arrayBuffer();
  const dv = new DataView(buf);
  if (buf.byteLength < 20 || dv.getUint32(0, true) !== 0x46546c67) {
    return "不是 .glb 檔（.gltf / .fbx / .vrm 要先轉成 .glb）。";
  }
  if (dv.getUint32(4, true) !== 2) return "GLB 版本要是 2.0。";
  const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", buf))]
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  const path = `${grantId}/${hash}.glb`;
  const sb = getSupabase();
  const up = await sb.storage
    .from("ai-office-avatars")
    .upload(path, new Blob([buf], { type: "model/gltf-binary" }), { contentType: "model/gltf-binary", upsert: false });
  // 同一個檔案傳過了（路徑是內容雜湊）就直接沿用
  if (up.error && !/exists|duplicate/i.test(up.error.message)) return "上傳失敗，請再試一次。";
  const { data, error } = await sb.rpc("mcp_set_agent_model", { p_grant_id: grantId, p_path: path });
  const r = data as { ok?: boolean; error?: string } | null;
  if (error || !r?.ok) return "存檔失敗，請再試一次。";
  return null;
}

function fmt(ts: string | null): string {
  if (!ts) return "—";
  return new Date(ts).toLocaleString("zh-TW", { timeZone: "Asia/Taipei", hour12: false });
}

function CopyBox({ value }: { value: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="flex items-center gap-2">
      <code className="min-w-0 flex-1 break-all rounded-md bg-zinc-100 px-3 py-2 text-xs dark:bg-zinc-800">{value}</code>
      <button
        type="button"
        onClick={() => {
          void navigator.clipboard.writeText(value);
          setCopied(true);
          setTimeout(() => setCopied(false), 1500);
        }}
        className="shrink-0 rounded-md border border-zinc-300 px-3 py-2 text-xs hover:bg-zinc-50 dark:border-zinc-700 dark:hover:bg-zinc-800"
      >
        {copied ? "已複製" : "複製"}
      </button>
    </div>
  );
}

export default function AiConnectPage() {
  const [loading, setLoading] = useState(true);
  const [allowed, setAllowed] = useState(false);
  const [stores, setStores] = useState<string[]>([]);
  const [conns, setConns] = useState<Conn[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [label, setLabel] = useState("Muse");
  const [newKey, setNewKey] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [modelBusy, setModelBusy] = useState<number | null>(null);

  const [reloadTick, setReloadTick] = useState(0);
  const load = useCallback(() => setReloadTick((n) => n + 1), []);

  useEffect(() => {
    let alive = true;
    void getSupabase()
      .rpc("mcp_my_connections")
      .then(({ data, error: err }) => {
        if (!alive) return;
        setLoading(false);
        if (err || !data) {
          setError("讀取失敗，請重新整理。");
          return;
        }
        const d = data as { allowed: boolean; stores: string[]; connections: Conn[] };
        setAllowed(d.allowed);
        setStores(d.stores ?? []);
        setConns(d.connections ?? []);
      });
    return () => {
      alive = false;
    };
  }, [reloadTick]);

  async function createKey() {
    setBusy(true);
    setError(null);
    const { data, error: err } = await getSupabase().rpc("mcp_key_create", { p_label: label });
    setBusy(false);
    const r = data as { key?: string; error?: string } | null;
    if (err || !r?.key) {
      setError(r?.error === "too_many_keys" ? "金鑰最多 10 把，請先中斷不用的。" : "產生失敗，請再試一次。");
      return;
    }
    setNewKey(r.key);
    load();
  }

  async function onModelFile(c: Conn, file: File | undefined) {
    if (!file) return;
    setError(null);
    setModelBusy(c.id);
    const err = await uploadModel(c.id, file);
    setModelBusy(null);
    if (err) setError(err);
    load();
  }

  async function clearModel(c: Conn) {
    if (!window.confirm(`「${c.agent_name || c.label}」改回內建人物？`)) return;
    const { error: err } = await getSupabase().rpc("mcp_set_agent_model", { p_grant_id: c.id, p_path: "" });
    if (err) setError("改回失敗，請再試一次。");
    load();
  }

  async function revoke(c: Conn) {
    const what = c.kind === "key" ? `金鑰「${c.label}」（…${c.key_hint}）` : `「${c.label}」的連線`;
    if (!window.confirm(`中斷${what}？中斷後那個助理就查不到資料了。`)) return;
    const { error: err } = await getSupabase().rpc("mcp_revoke", { p_grant_id: c.id });
    if (err) setError("中斷失敗，請再試一次。");
    load();
  }

  if (loading) return <div className="p-6 text-sm text-zinc-500">載入中…</div>;

  return (
    <div className="mx-auto max-w-3xl space-y-6 p-4 md:p-6">
      <div className="space-y-1">
        <h1 className="text-xl font-semibold">AI 助理連接（團購 ERP 助理）</h1>
        <p className="text-sm text-zinc-600 dark:text-zinc-400">
          把 ERP 接到你的 AI 助理，直接問「今天有誰還沒來拿」「這張單為什麼不能取」。助理只能查；經你同意後可以把多派的貨發到互助板，或用你這家店的 LINE 官方帳號發訊息給客人（每則都有紀錄）。看不到客人電話。
        </p>
      </div>

      {!allowed ? (
        <p className="rounded-md bg-amber-50 px-3 py-2 text-sm text-amber-800">
          這個帳號的角色不能連接 AI 助理（目前開放店長與總部）。
        </p>
      ) : (
        <>
          <p className="text-sm text-zinc-600 dark:text-zinc-400">助理看得到的門市：{stores.length ? stores.join("、") : "（無）"}</p>

          <StaffPushToggle />

          <section className="space-y-3 rounded-lg border border-zinc-200 p-4 dark:border-zinc-800">
            <h2 className="font-medium">Claude／Claude Duet</h2>
            <ol className="list-decimal space-y-1 pl-5 text-sm text-zinc-700 dark:text-zinc-300">
              <li>在 Claude 打開「設定 → 連接器 → 新增自訂連接器」。</li>
              <li>名稱填「團購 ERP 助理」，網址貼下面這串。</li>
              <li>按「連接」，會跳回這個後台，登入後按「允許」就完成。</li>
            </ol>
            <CopyBox value={CONNECTOR_URL} />
          </section>

          <section className="space-y-3 rounded-lg border border-zinc-200 p-4 dark:border-zinc-800">
            <h2 className="font-medium">只能貼金鑰的助理（例如 Meta Muse）</h2>
            <ol className="list-decimal space-y-1 pl-5 text-sm text-zinc-700 dark:text-zinc-300">
              <li>按下面「產生金鑰」，複製金鑰。</li>
              <li>在 Muse 開新對話，按「複製」把下面這句整段貼過去。</li>
              <li>Muse 跳出輸入金鑰的視窗時，貼上金鑰（不要貼在對話裡）。</li>
            </ol>
            <CopyBox value={`幫我建一個自訂連接器，名稱「團購 ERP 助理」，MCP 伺服器網址 ${CONNECTOR_URL} （streamable HTTP），驗證方式是 Bearer token，放在 Authorization 標頭。建好後每支工具測一次。`} />
            <p className="text-xs text-zinc-500">金鑰等於你的查詢權限，不要傳給別人。不要把網址用瀏覽器打開，也不要只複製一半。</p>
            <div className="flex flex-wrap items-center gap-2">
              <input
                value={label}
                onChange={(e) => setLabel(e.target.value)}
                maxLength={50}
                placeholder="這把金鑰給誰用"
                className="w-48 rounded-md border border-zinc-300 bg-white px-3 py-2 text-sm dark:border-zinc-700 dark:bg-zinc-900"
              />
              <SpinButton
                type="button"
                onClick={createKey}
                disabled={busy}
                className="rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
              >
                產生金鑰
              </SpinButton>
            </div>
            {newKey && (
              <div className="space-y-1 rounded-md bg-emerald-50 p-3 dark:bg-emerald-950/30">
                <p className="text-sm font-medium text-emerald-800 dark:text-emerald-300">
                  金鑰只會顯示這一次，請現在複製貼到助理裡。
                </p>
                <CopyBox value={newKey} />
              </div>
            )}
          </section>
        </>
      )}

      {error && <p className="rounded-md bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      <section className="space-y-2">
        <h2 className="font-medium">已連接</h2>
        {conns.length === 0 ? (
          <p className="text-sm text-zinc-500">還沒有連接任何助理。</p>
        ) : (
          <ul className="divide-y divide-zinc-200 rounded-lg border border-zinc-200 dark:divide-zinc-800 dark:border-zinc-800">
            {conns.map((c) => (
              <li key={c.id} className="flex items-center justify-between gap-3 px-4 py-3 text-sm">
                <div className="min-w-0">
                  <div className="font-medium">
                    {c.label}
                    <span className="ml-2 text-xs font-normal text-zinc-500">
                      {c.kind === "key" ? `金鑰 …${c.key_hint ?? ""}` : "登入連接"}
                    </span>
                  </div>
                  <div className="text-xs text-zinc-500">
                    建立 {fmt(c.created_at)}・最後使用 {fmt(c.last_used_at)}
                  </div>
                  <div className="mt-1 flex flex-wrap items-center gap-2 text-xs">
                    <span className="text-zinc-500">
                      AI 辦公室人物{c.agent_name ? `「${c.agent_name}」` : ""}：
                      {c.has_model ? "自訂 3D 模型" : "內建人物"}
                    </span>
                    <label className="cursor-pointer rounded-md border border-zinc-300 px-2 py-1 hover:bg-zinc-50 dark:border-zinc-700 dark:hover:bg-zinc-800">
                      {modelBusy === c.id ? "上傳中…" : c.has_model ? "換模型" : "上傳 .glb 模型"}
                      <input
                        type="file"
                        accept=".glb,model/gltf-binary"
                        className="hidden"
                        disabled={modelBusy !== null}
                        onChange={(e) => {
                          const f = e.target.files?.[0];
                          e.target.value = "";
                          void onModelFile(c, f);
                        }}
                      />
                    </label>
                    {c.has_model && (
                      <button
                        type="button"
                        onClick={() => void clearModel(c)}
                        className="rounded-md border border-zinc-300 px-2 py-1 hover:bg-zinc-50 dark:border-zinc-700 dark:hover:bg-zinc-800"
                      >
                        改回內建
                      </button>
                    )}
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() => void revoke(c)}
                  className="shrink-0 self-start rounded-md border border-red-300 px-3 py-1.5 text-xs text-red-700 hover:bg-red-50"
                >
                  中斷
                </button>
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}
