// set_agent_profile 的自訂 3D 模型：助理給 GLB（網址或 base64）→ 檢查 → 存進 ai-office-avatars。
// 後台辦公室只讀我們自己的空間，不直接讀外部網址。

export const AVATAR_BUCKET = "ai-office-avatars";
export const AVATAR_MAX_BYTES = 15 * 1024 * 1024;
const FETCH_TIMEOUT_MS = 20_000;

export type AvatarResult = { path: string; bytes: number } | { error: string; message: string };

const bad = (message: string): AvatarResult => ({ error: "bad_model", message });

/** 只收 https、不收 IP 位址與內部主機名（避免拿這支去打內網） */
export function checkModelUrl(raw: string): URL | string {
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    return "model_url 不是正確的網址。";
  }
  if (u.protocol !== "https:") return "model_url 要是 https 開頭的網址。";
  const h = u.hostname.toLowerCase();
  if (
    h === "localhost" || h.endsWith(".localhost") || h.endsWith(".local") || h.endsWith(".internal") ||
    !h.includes(".") || /^[0-9.]+$/.test(h) || h.includes(":") || h.startsWith("[")
  ) return "model_url 的網站不能用（請給公開網站上的檔案網址）。";
  if (u.username || u.password) return "model_url 不能帶帳號密碼。";
  return u;
}

/** GLB 2.0 檔頭：magic "glTF"、version 2、長度欄位跟實際一致 */
export function checkGlb(buf: Uint8Array): string | null {
  if (buf.byteLength < 20) return "檔案太小，不是 GLB。";
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  if (dv.getUint32(0, true) !== 0x46546c67) {
    return "不是 GLB 檔（要 .glb 二進位格式；.gltf 文字檔或 .fbx / .obj / .vrm 以外的格式都不行，請先轉成 .glb）。";
  }
  if (dv.getUint32(4, true) !== 2) return "GLB 版本要是 2.0。";
  if (dv.getUint32(8, true) !== buf.byteLength) return "GLB 檔案不完整（長度對不上），可能沒下載完。";
  return null;
}

async function readCapped(res: Response): Promise<Uint8Array | string> {
  const len = Number(res.headers.get("content-length") ?? "0");
  if (len > AVATAR_MAX_BYTES) return `檔案太大（上限 ${AVATAR_MAX_BYTES / 1024 / 1024}MB）。`;
  if (!res.body) return "下載不到內容。";
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > AVATAR_MAX_BYTES) {
      await reader.cancel();
      return `檔案太大（上限 ${AVATAR_MAX_BYTES / 1024 / 1024}MB）。`;
    }
    chunks.push(value);
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

async function download(raw: string): Promise<Uint8Array | string> {
  let url = checkModelUrl(raw);
  if (typeof url === "string") return url;
  // 自己跟轉址，每一跳都重新檢查
  for (let hop = 0; hop < 4; hop++) {
    let res: Response;
    try {
      res = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
    } catch {
      return "下載不到這個網址（逾時或連不上）。";
    }
    if (res.status >= 300 && res.status < 400) {
      const loc = res.headers.get("location");
      await res.body?.cancel();
      if (!loc) return "網址轉址失敗。";
      const next = checkModelUrl(new URL(loc, url).toString());
      if (typeof next === "string") return next;
      url = next;
      continue;
    }
    if (!res.ok) {
      await res.body?.cancel();
      return `下載失敗（HTTP ${res.status}），網址要是任何人都能直接下載的公開連結。`;
    }
    return await readCapped(res);
  }
  return "轉址太多次。";
}

function decodeBase64(s: string): Uint8Array | string {
  const b64 = s.replace(/^data:[^,]*,/, "").replace(/\s+/g, "");
  if (b64.length > Math.ceil(AVATAR_MAX_BYTES / 3) * 4) return `檔案太大（上限 ${AVATAR_MAX_BYTES / 1024 / 1024}MB）。`;
  try {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return "model_base64 不是正確的 base64。";
  }
}

/** 取得、檢查、上傳；回傳存放路徑 <grant_id>/<sha256>.glb */
export async function storeAvatar(
  opts: { supabaseUrl: string; serviceKey: string; grantId: number; url?: string; base64?: string },
): Promise<AvatarResult> {
  if (!opts.serviceKey) return { error: "not_configured", message: "伺服器沒有設定好，暫時不能存模型。" };
  const data = opts.url ? await download(opts.url) : decodeBase64(opts.base64 ?? "");
  if (typeof data === "string") return bad(data);
  const why = checkGlb(data);
  if (why) return bad(why);

  const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", data as Uint8Array<ArrayBuffer>))]
    .map((b) => b.toString(16).padStart(2, "0")).join("");
  const path = `${opts.grantId}/${hash}.glb`;
  const res = await fetch(`${opts.supabaseUrl}/storage/v1/object/${AVATAR_BUCKET}/${path}`, {
    method: "POST",
    headers: {
      apikey: opts.serviceKey,
      Authorization: `Bearer ${opts.serviceKey}`,
      "Content-Type": "model/gltf-binary",
      "x-upsert": "true",
      "Cache-Control": "max-age=31536000",
    },
    body: data as Uint8Array<ArrayBuffer>,
  });
  if (!res.ok) {
    const t = await res.text().catch(() => "");
    console.error("avatar upload failed", res.status, t.slice(0, 300));
    return { error: "upload_failed", message: "模型存不進去，請稍後再試。" };
  }
  return { path, bytes: data.byteLength };
}
