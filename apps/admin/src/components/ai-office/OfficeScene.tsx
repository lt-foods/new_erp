"use client";

// AI 辦公室的 3D 場景（three.js）。左邊商店、右邊倉庫（手機直式改成上下排）；每個連上 MCP 的助理是一個小人，
// 依所屬區域在不同工作站之間走動，做事時播對應動作，新動作在頭上冒對話框。
//
// 模型：public/ai-office/models（Kenney / Quaternius，全部 CC0，見 CREDITS.txt），meshopt 壓縮。
// 資料都從 props 來（useOfficeData：有新動作才拿 rpc_mcp_office），這裡只負責畫。
// 名牌與對話框用 HTML 疊在 canvas 上（中文字比 3D 文字清楚），每一格把頭頂座標投影到螢幕。

import { useEffect, useRef } from "react";
import * as THREE from "three";
import { OrbitControls } from "three/examples/jsm/controls/OrbitControls.js";
import { GLTFLoader, type GLTF } from "three/examples/jsm/loaders/GLTFLoader.js";
import { MeshoptDecoder } from "three/examples/jsm/libs/meshopt_decoder.module.js";
import { DRACOLoader } from "three/examples/jsm/loaders/DRACOLoader.js";
import { clone as cloneSkinned } from "three/examples/jsm/utils/SkeletonUtils.js";
import { withBasePath } from "@/lib/basePath";
import { getSupabase } from "@/lib/supabase";

export type OfficeAgent = {
  grant_id: number;
  name: string;
  zone: "store" | "warehouse";
  store: string;
  look: Record<string, string>;
};

export type OfficeEvent = {
  id: number;
  grant_id: number;
  tool: string;
  text: string;
  ok: boolean;
  at: string;
  /** message = 助理在助理動態上留的話（post_team_message）；action = 做了某件事 */
  kind?: "action" | "message";
  /** 系統 = 系統操作（只有管理員看得到）；留言 = 指定給某人；公告 = 給大家 */
  tag?: "系統" | "留言" | "公告";
};

type Props = {
  agents: OfficeAgent[];
  /** 新進來、要冒對話框的動作（依 id 遞增） */
  events: OfficeEvent[];
  /** 每位最近一次動作（決定初始站位） */
  lastTool: Record<number, string>;
};

// ------------------------------------------------------------------ 模型 --
// 線上是 GitHub Pages 的 /new_erp 底下：public 檔案的網址要自己補 basePath（<Link> 才會自動補）
const MODEL_BASE = withBasePath("/ai-office/models/");
let loader: GLTFLoader | null = null;
const cache = new Map<string, Promise<GLTF>>();
function getLoader(): GLTFLoader {
  if (!loader) {
    loader = new GLTFLoader();
    loader.setMeshoptDecoder(MeshoptDecoder);
    // 助理自己給的模型常是 Draco 壓縮（Blender / 各家 AI 生模型的預設）
    const draco = new DRACOLoader();
    draco.setDecoderPath(withBasePath("/ai-office/draco/"));
    loader.setDRACOLoader(draco);
  }
  return loader;
}
function loadUrl(url: string): Promise<GLTF> {
  let p = cache.get(url);
  if (!p) {
    p = getLoader().loadAsync(url);
    p.catch(() => cache.delete(url));
    cache.set(url, p);
  }
  return p;
}
function loadModel(name: string): Promise<GLTF> {
  return loadUrl(`${MODEL_BASE}${name}.glb`);
}

/** 助理自己給的 GLB（set_agent_profile 的 model_url，MCP 存進 ai-office-avatars）的網址 */
const AVATAR_PATH_RE = /^\d+\/[0-9a-f]{64}\.glb$/;
function avatarUrl(a: OfficeAgent): string | null {
  const path = a.look?.model_path;
  if (!path || !AVATAR_PATH_RE.test(path)) return null;
  try {
    return getSupabase().storage.from("ai-office-avatars").getPublicUrl(path).data.publicUrl;
  } catch {
    return null;
  }
}

const MINIS = [
  "mini_male_a", "mini_female_a", "mini_male_b", "mini_female_b", "mini_male_c", "mini_female_c",
  "mini_male_d", "mini_female_d", "mini_male_e", "mini_female_e", "mini_male_f", "mini_female_f",
];
const OTHER_CHARS = ["cat", "shiba", "robot_flyer", "slime_green"];

/** 依助理報上來的外型挑模型 */
function modelFor(a: OfficeAgent): string {
  const L = a.look ?? {};
  if (L.model && (MINIS.includes(L.model) || OTHER_CHARS.includes(L.model))) return L.model;
  switch (L.shape) {
    case "animal":
      return a.grant_id % 2 ? "cat" : "shiba";
    case "robot":
      return "robot_flyer";
    case "round":
    case "blob":
      return "slime_green";
    default:
      return MINIS[a.grant_id % MINIS.length];
  }
}

type FitOpts = { height?: number; width?: number; x: number; z: number; y?: number; rotY?: number };

/** 把物件縮放到指定高度（或寬度）、底部貼地、中心放在 (x, z) */
function fit(obj: THREE.Object3D, o: FitOpts) {
  obj.rotation.y = o.rotY ?? 0;
  obj.updateMatrixWorld(true);
  const b = new THREE.Box3().setFromObject(obj);
  const size = b.getSize(new THREE.Vector3());
  const s = o.height ? o.height / (size.y || 1) : (o.width ?? 1) / (Math.max(size.x, size.z) || 1);
  obj.scale.multiplyScalar(s);
  obj.updateMatrixWorld(true);
  b.setFromObject(obj);
  const c = b.getCenter(new THREE.Vector3());
  obj.position.x += o.x - c.x;
  obj.position.z += o.z - c.z;
  obj.position.y += (o.y ?? 0) - b.min.y;
  obj.traverse((n) => {
    const m = n as THREE.Mesh;
    if (m.isMesh) {
      m.castShadow = true;
      m.receiveShadow = true;
      // 場景沒有環境貼圖，金屬材質會整片變黑 → 一律當成非金屬
      const mm = m.material as THREE.MeshStandardMaterial;
      if (mm && "metalness" in mm && mm.metalness > 0) {
        m.material = mm.clone();
        (m.material as THREE.MeshStandardMaterial).metalness = 0;
      }
    }
  });
  return obj;
}

function prop(parent: THREE.Object3D, name: string, o: FitOpts) {
  void loadModel(name)
    .then((g) => {
      const obj = g.scene.clone(true);
      if (name === "crate") {
        // 原貼圖在這個打光下偏紫，改成紙箱色
        const cardboard = mat("#c9955b");
        obj.traverse((n) => {
          if ((n as THREE.Mesh).isMesh) (n as THREE.Mesh).material = cardboard;
        });
      }
      parent.add(fit(obj, o));
    })
    .catch(() => null);
}

// ------------------------------------------------------------------ 場地 --
// 原本 12 × 10，人一多就擠成一團 → 放大成 17 × 13；擺設照比例攤開（KX / KZ），人物大小不變
const ROOM_W = 17;
const ROOM_D = 13;
const KX = ROOM_W / 12;
const KZ = ROOM_D / 10;
const sx = (dx: number) => dx * KX;
const sz = (z: number) => z * KZ;
const STORE_X = -ROOM_W / 2 - 0.25; // 商店中心
const WH_X = ROOM_W / 2 + 0.25; // 倉庫中心

type StationKey = "counter" | "line" | "shelf" | "desk" | "aid" | "lounge";

const STATIONS: Record<"store" | "warehouse", Record<StationKey, [number, number]>> = {
  store: {
    counter: [STORE_X + sx(-2.4), sz(1.0)],
    line: [STORE_X + sx(3.8), sz(2.4)],
    shelf: [STORE_X + sx(-3.6), -ROOM_D / 2 + 2.4], // 貼著後牆的貨架
    desk: [STORE_X + sx(2.6), sz(-2.0)],
    aid: [STORE_X + sx(0.2), -ROOM_D / 2 + 1.6], // 互助板掛在後牆
    lounge: [STORE_X + sx(0.2), sz(2.6)],
  },
  warehouse: {
    counter: [WH_X + sx(-3.4), sz(2.2)],
    line: [WH_X + sx(-0.6), sz(3.0)],
    shelf: [WH_X + sx(2.4), sz(-1.4)],
    desk: [WH_X + sx(-3.4), sz(-2.0)],
    aid: [WH_X + sx(-0.2), -ROOM_D / 2 + 1.6],
    lounge: [WH_X + sx(3.4), sz(3.2)],
  },
};

function stationOf(tool: string | undefined): StationKey {
  switch (tool) {
    case "notify_pickup":
    case "send_line_message":
      return "line";
    case "get_stock":
    case "list_stockouts":
    case "list_incoming_transfers":
    case "list_restock_requests":
    case "search_products":
      return "shelf";
    case "list_campaigns":
    case "list_scheduled_campaigns":
    case "campaign_history":
    case "get_campaign":
    case "sales_summary":
    case "top_items":
      return "desk";
    case "list_aid_surplus":
    case "post_aid_surplus":
    case "list_aid_board":
      return "aid";
    case "get_order":
    case "list_pending_pickups":
    case "find_customer_orders":
    case "find_members":
    case "get_today_briefing":
    case "list_my_stores":
      return "counter";
    default:
      return "lounge";
  }
}

function color(v: string | undefined, fallback: string): THREE.Color {
  const c = new THREE.Color(fallback);
  if (!v) return c;
  try {
    c.setStyle(v);
  } catch {
    /* 不認得的顏色就用預設 */
  }
  return c;
}

const PALETTE = ["#f4a261", "#2a9d8f", "#e76f51", "#8ab17d", "#6d6875", "#457b9d", "#e9c46a", "#b5838d"];

function mat(c: THREE.ColorRepresentation) {
  return new THREE.MeshStandardMaterial({ color: c, roughness: 0.85, metalness: 0.02 });
}

function box(w: number, h: number, d: number, c: THREE.ColorRepresentation, x: number, y: number, z: number) {
  const m = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), mat(c));
  m.position.set(x, y, z);
  m.castShadow = true;
  m.receiveShadow = true;
  return m;
}

// 牆上的板子用 canvas 畫字
function textPlane(text: string, w: number, h: number, bg: string, fg: string) {
  const cv = document.createElement("canvas");
  cv.width = 512;
  cv.height = Math.round((512 * h) / w);
  const ctx = cv.getContext("2d")!;
  ctx.fillStyle = bg;
  ctx.fillRect(0, 0, cv.width, cv.height);
  ctx.strokeStyle = "rgba(0,0,0,0.15)";
  ctx.lineWidth = 12;
  ctx.strokeRect(0, 0, cv.width, cv.height);
  ctx.fillStyle = fg;
  ctx.font = `bold ${Math.round(cv.height * 0.42)}px "Noto Sans TC", "PingFang TC", sans-serif`;
  ctx.textAlign = "center";
  ctx.textBaseline = "middle";
  ctx.fillText(text, cv.width / 2, cv.height / 2 + 4);
  const tex = new THREE.CanvasTexture(cv);
  tex.colorSpace = THREE.SRGBColorSpace;
  return new THREE.Mesh(new THREE.PlaneGeometry(w, h), new THREE.MeshBasicMaterial({ map: tex }));
}

function buildRoom(world: THREE.Object3D, cx: number, kind: "store" | "warehouse") {
  const g = new THREE.Group();
  world.add(g);
  const store = kind === "store";

  // 地板：商店木地板、倉庫水泥地＋黃色走道線
  const floor = new THREE.Mesh(new THREE.BoxGeometry(ROOM_W, 0.2, ROOM_D), mat(store ? "#e3c29b" : "#a9b0b7"));
  floor.position.set(cx, -0.1, 0);
  floor.receiveShadow = true;
  g.add(floor);
  if (store) {
    for (let i = -ROOM_W / 2 + 0.75; i < ROOM_W / 2; i += 1.5) {
      const s = box(0.03, 0.005, ROOM_D, "#d2ae85", cx + i, 0.003, 0);
      s.castShadow = false;
      g.add(s);
    }
  } else {
    for (const z of [-0.6, 1.4]) {
      const s = box(ROOM_W - 1, 0.005, 0.08, "#f4c430", cx, 0.003, sz(z));
      s.castShadow = false;
      g.add(s);
    }
  }

  const wallC = store ? "#fbf1e3" : "#d5dade";
  const trim = store ? "#e76f51" : "#457b9d";
  g.add(box(ROOM_W, 2.6, 0.2, wallC, cx, 1.3, -ROOM_D / 2)); // 後牆
  g.add(box(ROOM_W, 0.25, 0.22, trim, cx, 0.12, -ROOM_D / 2 + 0.01));
  const sideX = store ? cx - ROOM_W / 2 : cx + ROOM_W / 2;
  const side = box(0.2, 2.6, ROOM_D, wallC, sideX, 1.3, 0); // 外側牆
  side.userData.outerWall = kind;
  g.add(side);

  const S = STATIONS[kind];
  const back = -ROOM_D / 2 + 0.35;

  // 互助板
  const board = textPlane("🤝 互助板", 1.8, 1.1, "#fff3b0", "#6d4c41");
  board.position.set(S.aid[0], 1.55, -ROOM_D / 2 + 0.12);
  g.add(board);

  // LINE 手機站（落地架＋綠色手機）
  g.add(box(0.12, 1.1, 0.12, "#555", S.line[0], 0.55, S.line[1] - 0.7));
  g.add(box(0.42, 0.7, 0.06, "#06c755", S.line[0], 1.35, S.line[1] - 0.7));
  const ln = textPlane("LINE", 0.34, 0.16, "#06c755", "#fff");
  ln.position.set(S.line[0], 1.35, S.line[1] - 0.66);
  g.add(ln);

  // 共用：辦公桌＋螢幕＋鍵盤＋椅子
  prop(g, "desk", { width: 1.8, x: S.desk[0], z: S.desk[1] - 1.0 });
  prop(g, "computerScreen", { width: 0.7, x: S.desk[0], z: S.desk[1] - 1.15, y: 0.8 });
  prop(g, "computerKeyboard", { width: 0.5, x: S.desk[0], z: S.desk[1] - 0.85, y: 0.8 });
  prop(g, "chairDesk", { height: 1.0, x: S.desk[0] + 0.9, z: S.desk[1] - 0.2, rotY: Math.PI });

  // 休息區：沙發＋地毯＋茶几＋盆栽
  prop(g, "rugRound", { width: 2.6, x: S.lounge[0], z: S.lounge[1] + 0.6 });
  prop(g, "loungeSofa", { width: 2.0, x: S.lounge[0], z: S.lounge[1] + 1.6, rotY: Math.PI });
  prop(g, "tableCoffee", { width: 1.0, x: S.lounge[0], z: S.lounge[1] + 0.5 });
  prop(g, "pottedPlant", { height: 1.3, x: S.lounge[0] + 1.6, z: S.lounge[1] + 1.5 });

  if (store) {
    // 櫃台＋收銀機
    prop(g, "kitchenCabinet", { width: 1.1, x: S.counter[0] - 0.55, z: S.counter[1] - 1.0, rotY: Math.PI });
    prop(g, "kitchenCabinet", { width: 1.1, x: S.counter[0] + 0.55, z: S.counter[1] - 1.0, rotY: Math.PI });
    prop(g, "radio", { width: 0.45, x: S.counter[0] + 0.5, z: S.counter[1] - 1.0, y: 0.95 });
    prop(g, "cake", { width: 0.4, x: S.counter[0] - 0.5, z: S.counter[1] - 1.0, y: 0.95 });
    // 貨架（開放層架）＋食物
    const foods = ["apple", "banana", "carrot", "cheese", "cookie", "donut", "watermelon", "pumpkin"];
    for (let i = 0; i < 3; i++) {
      const x = S.shelf[0] - 1.6 + i * 1.3;
      prop(g, "bookcaseOpen", { height: 2.0, x, z: back });
      for (let j = 0; j < 2; j++)
        prop(g, foods[(i * 2 + j) % foods.length], { width: 0.35, x: x - 0.25 + j * 0.5, z: back + 0.05, y: 2.0 });
    }
    // 蔬果攤
    prop(g, "tableCoffee", { width: 1.4, x: S.shelf[0] - 0.2, z: S.shelf[1] + 1.4 });
    ["watermelon", "pumpkin", "apple", "banana"].forEach((f, i) =>
      prop(g, f, { width: 0.4, x: S.shelf[0] - 0.65 + i * 0.3, z: S.shelf[1] + 1.4, y: 0.42 }),
    );
    // 冰箱、燈、小盆栽、地墊
    prop(g, "kitchenFridgeBuiltIn", { height: 2.2, x: cx + ROOM_W / 2 - 0.8, z: back + 0.1 });
    prop(g, "lampRoundFloor", { height: 1.6, x: cx - ROOM_W / 2 + 0.7, z: ROOM_D / 2 - 1.2 });
    prop(g, "plantSmall1", { height: 0.6, x: S.counter[0] + 1.6, z: S.counter[1] - 1.0 });
    prop(g, "rugRectangle", { width: 2.6, x: S.counter[0], z: S.counter[1] + 0.2 });
  } else {
    // 高貨架＋木箱
    for (let r = 0; r < 3; r++) {
      const z = sz(-3.2 + r * 1.7);
      const rx = cx + sx(4.2);
      for (const dx of [-0.8, 0.8]) g.add(box(0.1, 2.5, 1.2, "#e76f51", rx + dx, 1.25, z));
      for (let lv = 0; lv < 3; lv++) {
        g.add(box(1.7, 0.06, 1.2, "#3d5a80", rx, 0.15 + lv * 0.85, z));
        prop(g, lv === 1 ? "barrel" : "crate", { width: 0.6, x: rx - 0.35, z, y: 0.18 + lv * 0.85 });
        prop(g, "crate", { width: 0.6, x: rx + 0.38, z, y: 0.18 + lv * 0.85 });
      }
    }
    // 收貨台＋棧板上的箱子
    g.add(box(2.4, 0.9, 0.9, "#6c757d", S.counter[0], 0.45, S.counter[1] - 1.0));
    prop(g, "crate", { width: 0.6, x: S.counter[0] - 0.6, z: S.counter[1] - 1.0, y: 0.9 });
    for (let i = 0; i < 2; i++) {
      g.add(box(1.2, 0.14, 1.2, "#8b6b4a", cx + sx(-0.2) + i * 1.6, 0.07, sz(0.4)));
      prop(g, "crate", { width: 0.9, x: cx + sx(-0.2) + i * 1.6, z: sz(0.4), y: 0.14 });
      prop(g, "crate", { width: 0.7, x: cx + sx(-0.2) + i * 1.6, z: sz(0.4), y: 0.75 });
    }
    prop(g, "barrels", { width: 1.2, x: cx - ROOM_W / 2 + 1.0, z: back + 0.4 });
    // 貨車停在門口
    prop(g, "delivery_van", { width: 2.4, x: cx + sx(1.0), z: ROOM_D / 2 - 1.3, rotY: -Math.PI / 2 });
  }
}

// ------------------------------------------------------------------ 角色 --
type Char = {
  agent: OfficeAgent;
  group: THREE.Group;
  mixer: THREE.AnimationMixer | null;
  actions: Record<string, THREE.AnimationAction>;
  current: string;
  headTop: number;
  target: THREE.Vector3;
  station: StationKey;
  workUntil: number;
  nextWander: number;
  label: HTMLDivElement;
  bubble: HTMLDivElement;
  bubbleUntil: number;
  queue: string[];
};

/** 動畫名稱對照：各家模型名字不一樣（Kenney 小寫、Quaternius「Armature|Walk」） */
function pickClip(clips: THREE.AnimationClip[], ...names: string[]) {
  for (const n of names) {
    const re = new RegExp(`(^|\\|)${n}$`, "i");
    const c = clips.find((x) => re.test(x.name));
    if (c) return c;
  }
  return null;
}

const WORK_CLIP: Record<StationKey, string[]> = {
  counter: ["interact-right", "Yes", "Idle_Eating", "Idle"],
  line: ["emote-yes", "Yes", "Headbutt", "Idle"],
  shelf: ["pick-up", "Eating", "Idle_Eating", "Idle"],
  desk: ["interact-left", "holding-both", "Dance", "Idle"],
  aid: ["holding-both", "Yes", "Idle_2", "Idle"],
  lounge: ["sit", "Idle_2", "Idle"],
};

function gearMesh(g: THREE.Group, geo: THREE.BufferGeometry, c: THREE.ColorRepresentation, x: number, y: number, z: number) {
  const m = new THREE.Mesh(geo, mat(c));
  m.position.set(x, y, z);
  m.castShadow = true;
  g.add(m);
  return m;
}

/** 帽子：原點在頭頂，r = 頭的半寬 */
function buildHat(L: Record<string, string>, r: number): THREE.Group {
  const g = new THREE.Group();
  const c = color(L.hat_color, "#222");
  switch (L.hat) {
    case "cap":
      gearMesh(g, new THREE.SphereGeometry(r * 0.9, 16, 10, 0, Math.PI * 2, 0, Math.PI / 2), c, 0, -r * 0.15, 0);
      gearMesh(g, new THREE.BoxGeometry(r * 1.1, 0.03, r * 0.8), c, 0, -r * 0.12, r * 0.8);
      break;
    case "bucket":
      gearMesh(g, new THREE.CylinderGeometry(r * 0.75, r * 0.95, r * 0.55, 18), c, 0, 0, 0);
      gearMesh(g, new THREE.CylinderGeometry(r * 1.35, r * 1.35, 0.03, 22), c, 0, -r * 0.25, 0);
      break;
    case "beanie":
      gearMesh(g, new THREE.SphereGeometry(r * 0.95, 16, 10, 0, Math.PI * 2, 0, Math.PI / 2), c, 0, -r * 0.15, 0);
      gearMesh(g, new THREE.SphereGeometry(r * 0.18, 8, 8), "#fff", 0, r * 0.8, 0);
      break;
    case "crown":
      gearMesh(g, new THREE.CylinderGeometry(r * 0.6, r * 0.6, r * 0.4, 6, 1, true), color(L.hat_color, "#ffd166"), 0, r * 0.15, 0);
      break;
    case "bow":
      gearMesh(g, new THREE.SphereGeometry(r * 0.25, 10, 8), color(L.hat_color, "#ff4d6d"), -r * 0.3, 0, 0).scale.set(1.4, 0.8, 0.6);
      gearMesh(g, new THREE.SphereGeometry(r * 0.25, 10, 8), color(L.hat_color, "#ff4d6d"), r * 0.3, 0, 0).scale.set(1.4, 0.8, 0.6);
      break;
    case "leaf":
      gearMesh(g, new THREE.ConeGeometry(r * 0.2, r * 0.7, 8), color(L.hat_color, "#2d6a4f"), 0, r * 0.3, 0).rotation.z = 0.4;
      break;
    case "ears":
      gearMesh(g, new THREE.ConeGeometry(r * 0.25, r * 0.5, 10), color(L.hat_color, "#e9c46a"), -r * 0.6, r * 0.1, 0);
      gearMesh(g, new THREE.ConeGeometry(r * 0.25, r * 0.5, 10), color(L.hat_color, "#e9c46a"), r * 0.6, r * 0.1, 0);
      break;
  }
  return g;
}

/** 脖子上的配件：原點在脖子（頭的骨頭原點） */
function buildNeck(L: Record<string, string>, r: number): THREE.Group {
  const g = new THREE.Group();
  const c = color(L.accessory_color, "#444");
  switch (L.accessory) {
    case "scarf":
      gearMesh(g, new THREE.TorusGeometry(r * 0.6, r * 0.16, 8, 20), c, 0, 0, 0).rotation.x = Math.PI / 2;
      gearMesh(g, new THREE.BoxGeometry(r * 0.25, r * 0.6, r * 0.12), c, r * 0.25, -r * 0.35, r * 0.55);
      break;
    case "tie":
      gearMesh(g, new THREE.BoxGeometry(r * 0.18, r * 0.6, 0.02), color(L.accessory_color, "#d62828"), 0, -r * 0.4, r * 0.6);
      break;
    case "apron":
      gearMesh(g, new THREE.BoxGeometry(r * 1.0, r * 1.1, 0.02), color(L.accessory_color, "#f1faee"), 0, -r * 0.9, r * 0.62);
      break;
  }
  return g;
}

async function buildCharacter(a: OfficeAgent) {
  // 助理自己給的模型優先；載不到（檔案壞、被刪）就退回內建人物
  const custom = avatarUrl(a);
  let gltf: GLTF | null = null;
  if (custom) gltf = await loadUrl(custom).catch(() => null);
  const name = gltf ? "custom" : modelFor(a);
  if (!gltf) gltf = await loadModel(name);
  const model = cloneSkinned(gltf.scene) as THREE.Object3D;
  const L = a.look ?? {};
  const height = name === "custom" ? 2.0 : name.startsWith("mini_") ? 2.1 : name === "robot_flyer" ? 1.8 : 1.2;
  fit(model, { height, x: 0, z: 0 });

  // 史萊姆原色太暗：換成助理指定的身體色（沒指定就亮綠）
  if (name === "slime_green") {
    model.traverse((o) => {
      const m = o as THREE.Mesh;
      if (m.isMesh && (m.material as THREE.Material).name === "Green_Main") {
        const mm = (m.material as THREE.MeshStandardMaterial).clone();
        mm.color = color(L.body_color, "#6cc56a");
        mm.roughness = 0.35;
        m.material = mm;
      }
    });
  }

  // 蔬菜 / 水果身形：整隻染色（Kenney 小人是貼圖，用顏色相乘）
  if (name !== "custom" && (L.shape === "vegetable" || L.shape === "fruit") && L.body_color) {
    const tint = color(L.body_color, "#7fb069").lerp(new THREE.Color("#ffffff"), 0.35);
    model.traverse((o) => {
      const m = o as THREE.Mesh;
      if (m.isMesh) {
        const mm = (m.material as THREE.MeshStandardMaterial).clone();
        mm.color.multiply(tint);
        m.material = mm;
      }
    });
  }

  const group = new THREE.Group();
  group.add(model);
  group.updateMatrixWorld(true);
  const bbox = new THREE.Box3().setFromObject(model);
  const top = bbox.max.y;
  const r = Math.max(0.12, Math.min(bbox.max.x - bbox.min.x, bbox.max.z - bbox.min.z) * 0.45);

  // 帽子 / 配件掛在頭的骨頭上，跟著動畫動
  let head: THREE.Object3D | null = null;
  model.traverse((o) => {
    if (!head && /^head$/i.test(o.name)) head = o;
  });
  const attach = (obj: THREE.Object3D, worldY: number) => {
    if (!obj.children.length) return;
    const h = head as THREE.Object3D | null;
    if (h) {
      const hp = h.getWorldPosition(new THREE.Vector3());
      obj.position.copy(h.worldToLocal(new THREE.Vector3(hp.x, worldY, hp.z)));
      obj.quaternion.copy(h.getWorldQuaternion(new THREE.Quaternion()).invert());
      const ws = h.getWorldScale(new THREE.Vector3());
      obj.scale.set(1 / ws.x, 1 / ws.y, 1 / ws.z);
      h.add(obj);
    } else {
      obj.position.y = worldY;
      group.add(obj);
    }
  };
  // 自訂模型就是助理想要的樣子，不再幫它加帽子配件
  const gear = name === "custom" ? {} : L;
  attach(buildHat(gear, r), top);
  const neckY = head ? (head as THREE.Object3D).getWorldPosition(new THREE.Vector3()).y : top - r * 2;
  attach(buildNeck(gear, r), neckY);

  // 腳下的色圈（區分是誰）
  const ring = new THREE.Mesh(
    new THREE.RingGeometry(0.5, 0.62, 28),
    new THREE.MeshBasicMaterial({ color: PALETTE[a.grant_id % PALETTE.length], transparent: true, opacity: 0.85, side: THREE.DoubleSide }),
  );
  ring.rotation.x = -Math.PI / 2;
  ring.position.y = 0.012;
  group.add(ring);

  const mixer = gltf.animations.length ? new THREE.AnimationMixer(model) : null;
  const actions: Record<string, THREE.AnimationAction> = {};
  if (mixer) {
    const reg = (key: string, ...names: string[]) => {
      const c = pickClip(gltf.animations, ...names);
      if (c) actions[key] = mixer.clipAction(c);
    };
    reg("idle", "idle", "Idle_\\w*", "\\w*idle\\w*", "stand\\w*", "breath\\w*");
    reg("walk", "walk", "Walk_\\w*", "\\w*walk\\w*", "run", "\\w*run\\w*");
    // 自訂模型的動畫名字五花八門：認不出 idle 就拿第一段當 idle
    if (!actions.idle) actions.idle = mixer.clipAction(gltf.animations[0]);
    (Object.keys(WORK_CLIP) as StationKey[]).forEach((k) => reg(`work:${k}`, ...WORK_CLIP[k]));
  }
  const hasHat = name !== "custom" && !!L.hat && L.hat !== "none";
  return { group, mixer, actions, headTop: top + (hasHat ? r * 0.9 : 0.1) };
}

function play(c: Char, key: string) {
  const k = c.actions[key] ? key : "idle";
  const next = c.actions[k];
  if (!next || c.current === k) return;
  const prev = c.actions[c.current];
  next.reset().setEffectiveWeight(1).fadeIn(0.25).play();
  if (prev && prev !== next) prev.fadeOut(0.25);
  c.current = k;
}

function turnTo(c: Char, want: number, rate: number) {
  let d = want - c.group.rotation.y;
  d = Math.atan2(Math.sin(d), Math.cos(d));
  c.group.rotation.y += d * Math.min(1, rate);
}

// ------------------------------------------------------------------ 元件 --
export default function OfficeScene({ agents, events, lastTool }: Props) {
  const wrapRef = useRef<HTMLDivElement>(null);
  const overlayRef = useRef<HTMLDivElement>(null);
  const stateRef = useRef<{ world: THREE.Object3D; chars: Map<number, Char>; seenEvent: number; building: Set<number> } | null>(null);
  const lastToolRef = useRef(lastTool);
  const agentsRef = useRef(agents);
  const eventsRef = useRef(events);
  useEffect(() => {
    lastToolRef.current = lastTool;
    agentsRef.current = agents;
    eventsRef.current = events;
  }, [lastTool, agents, events]);

  // 場景只建一次
  useEffect(() => {
    const wrap = wrapRef.current!;
    const overlay = overlayRef.current!;
    const renderer = new THREE.WebGLRenderer({ antialias: true });
    renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
    renderer.shadowMap.enabled = true;
    renderer.shadowMap.type = THREE.PCFSoftShadowMap;
    renderer.toneMapping = THREE.ACESFilmicToneMapping;
    renderer.toneMappingExposure = 1.05;
    wrap.appendChild(renderer.domElement);

    const scene = new THREE.Scene();
    scene.background = new THREE.Color("#e8eef4");

    const camera = new THREE.OrthographicCamera(-10, 10, 10, -10, 0.1, 200);
    const controls = new OrbitControls(camera, renderer.domElement);
    controls.enableDamping = true;
    controls.minZoom = 0.6;
    controls.maxZoom = 4;
    controls.maxPolarAngle = Math.PI / 2.4;

    scene.add(new THREE.HemisphereLight("#ffffff", "#c9b8a6", 1.5));
    const sun = new THREE.DirectionalLight("#fff4e0", 2.0);
    sun.position.set(8, 16, 10);
    sun.castShadow = true;
    sun.shadow.mapSize.set(2048, 2048);
    sun.shadow.bias = -0.0005;
    Object.assign(sun.shadow.camera, { left: -26, right: 26, top: 26, bottom: -26 });
    scene.add(sun);

    // 所有東西掛在 world 底下：直式畫面（手機）把整個辦公室轉 90°，商店 / 倉庫改成上下排
    const world = new THREE.Group();
    scene.add(world);
    buildRoom(world, STORE_X, "store");
    buildRoom(world, WH_X, "warehouse");
    // 中間隔間牆（留門口）
    const part = sz(3.6);
    world.add(box(0.25, 2.6, part, "#e0e4e8", 0, 1.3, -ROOM_D / 2 + part / 2));
    world.add(box(0.25, 2.6, part, "#e0e4e8", 0, 1.3, ROOM_D / 2 - part / 2));

    const chars = new Map<number, Char>();
    stateRef.current = { world, chars, seenEvent: 0, building: new Set() };

    // 依畫面比例把整個辦公室剛好放進鏡頭
    const corners: THREE.Vector3[] = [];
    for (const x of [-ROOM_W - 0.5, ROOM_W + 0.5])
      for (const y of [0, 3.3])
        for (const z of [-ROOM_D / 2, ROOM_D / 2]) corners.push(new THREE.Vector3(x, y, z));
    const v = new THREE.Vector3();
    const resize = () => {
      const w = wrap.clientWidth;
      const h = wrap.clientHeight;
      if (!w || !h) return;
      renderer.setSize(w, h);
      const aspect = w / h;
      // 直式：轉 -90° → 商店在上、倉庫在下，鏡頭改從正前方看；倉庫外牆會擋在最前面，直式時拿掉
      const portrait = aspect < 0.9;
      world.rotation.y = portrait ? -Math.PI / 2 : 0;
      world.traverse((o) => {
        if (o.userData.outerWall === "warehouse") o.visible = !portrait;
      });
      world.updateMatrixWorld(true);
      if (portrait) camera.position.set(3, 22, 14);
      else camera.position.set(7, 19, 21); // 偏正面：兩間並排時畫面比較滿
      camera.lookAt(0, 0, 0);
      controls.target.set(0, 0, 0);
      camera.zoom = 1;
      camera.updateMatrixWorld(true);
      let x0 = Infinity, x1 = -Infinity, y0 = Infinity, y1 = -Infinity;
      for (const c of corners) {
        v.copy(c).applyMatrix4(world.matrixWorld).applyMatrix4(camera.matrixWorldInverse);
        x0 = Math.min(x0, v.x); x1 = Math.max(x1, v.x); y0 = Math.min(y0, v.y); y1 = Math.max(y1, v.y);
      }
      const pad = 0.4;
      let W = x1 - x0 + pad * 2;
      let H = y1 - y0 + pad * 2;
      if (W / H < aspect) W = H * aspect;
      else H = W / aspect;
      const cx = (x0 + x1) / 2;
      const cy = (y0 + y1) / 2;
      camera.left = cx - W / 2;
      camera.right = cx + W / 2;
      camera.top = cy + H / 2;
      camera.bottom = cy - H / 2;
      camera.updateProjectionMatrix();
    };
    resize();
    const ro = new ResizeObserver(resize);
    ro.observe(wrap);

    // 區域名牌（HTML，轉向後照樣看得到）
    const zoneTags = (
      [
        ["🛒 商店", new THREE.Vector3(STORE_X, 2.9, -ROOM_D / 2), "bg-orange-500"],
        ["📦 倉庫", new THREE.Vector3(WH_X, 2.9, -ROOM_D / 2), "bg-slate-700"],
      ] as const
    ).map(([text, at, bg]) => {
      const el = document.createElement("div");
      el.className = `pointer-events-none absolute left-0 top-0 rounded-md ${bg} px-2.5 py-1 text-xs font-bold text-white shadow`;
      el.textContent = text;
      overlay.appendChild(el);
      return { el, at };
    });

    const clock = new THREE.Clock();
    const tmp = new THREE.Vector3();
    let raf = 0;
    const tick = () => {
      raf = requestAnimationFrame(tick);
      const dt = Math.min(clock.getDelta(), 0.05);
      const now = performance.now();
      const w = wrap.clientWidth;
      const h = wrap.clientHeight;

      chars.forEach((c, gid) => {
        const pos = c.group.position;
        tmp.copy(c.target).sub(pos);
        tmp.y = 0;
        const dist = tmp.length();
        if (dist > 0.05) {
          pos.addScaledVector(tmp.normalize(), Math.min(dist, dt * 1.8));
          turnTo(c, Math.atan2(tmp.x, tmp.z), dt * 10);
          play(c, "walk");
        } else if (now < c.workUntil) {
          // 工作中：面向工作站
          turnTo(c, c.station === "lounge" ? 0 : Math.PI, dt * 6);
          play(c, `work:${c.station}`);
        } else {
          play(c, c.station === "lounge" ? "work:lounge" : "idle");
          if (now > c.nextWander) {
            // 閒下來就在自己的區域晃晃
            const keys = Object.keys(STATIONS[c.agent.zone]) as StationKey[];
            setTarget(c, keys[Math.floor(Math.random() * keys.length)], gid);
            c.nextWander = now + 10000 + Math.random() * 10000;
          }
        }
        c.mixer?.update(dt);

        // 名牌與對話框
        c.group.getWorldPosition(tmp);
        tmp.y += c.headTop;
        tmp.project(camera);
        const sx = (tmp.x * 0.5 + 0.5) * w;
        const sy = (-tmp.y * 0.5 + 0.5) * h;
        c.label.style.transform = `translate(${sx}px, ${sy}px) translate(-50%, 0)`;
        if (now > c.bubbleUntil && c.queue.length) {
          c.bubble.textContent = c.queue.shift()!;
          c.bubbleUntil = now + 6000;
        }
        const showing = now < c.bubbleUntil;
        c.bubble.style.opacity = showing ? "1" : "0";
        c.bubble.style.transform = `translate(${sx}px, ${sy - 8}px) translate(-50%, -100%) scale(${showing ? 1 : 0.85})`;
      });

      for (const z of zoneTags) {
        tmp.copy(z.at).applyMatrix4(world.matrixWorld).project(camera);
        z.el.style.transform = `translate(${(tmp.x * 0.5 + 0.5) * w}px, ${(-tmp.y * 0.5 + 0.5) * h}px) translate(-50%, -50%)`;
      }

      controls.update();
      renderer.render(scene, camera);
    };
    tick();

    return () => {
      cancelAnimationFrame(raf);
      ro.disconnect();
      controls.dispose();
      chars.forEach((c) => c.mixer?.stopAllAction());
      renderer.dispose();
      renderer.domElement.remove();
      overlay.innerHTML = "";
      stateRef.current = null;
    };
  }, []);

  // 角色增減
  useEffect(() => {
    const st = stateRef.current;
    const overlay = overlayRef.current;
    if (!st || !overlay) return;
    const want = new Map(agents.map((a) => [a.grant_id, a]));

    st.chars.forEach((c, gid) => {
      const a = want.get(gid);
      // 已經不在，或外型 / 名字 / 區域變了 → 拆掉重建
      if (!a || JSON.stringify(a) !== JSON.stringify(c.agent)) {
        c.mixer?.stopAllAction();
        st.world.remove(c.group);
        c.label.remove();
        c.bubble.remove();
        st.chars.delete(gid);
      }
    });

    agents.forEach((a, i) => {
      if (st.chars.has(a.grant_id) || st.building.has(a.grant_id)) return;
      st.building.add(a.grant_id);
      void buildCharacter(a)
        .then(({ group, mixer, actions, headTop }) => {
          st.building.delete(a.grant_id);
          if (stateRef.current !== st) return; // 場景已拆
          const latest = agentsRef.current.find((x) => x.grant_id === a.grant_id);
          if (!latest || JSON.stringify(latest) !== JSON.stringify(a)) return;

          const label = document.createElement("div");
          label.className =
            "pointer-events-none absolute left-0 top-0 whitespace-nowrap rounded-full bg-white/90 px-2 py-0.5 text-[11px] font-medium text-zinc-800 shadow";
          label.textContent = `${a.look?.emoji ? a.look.emoji + " " : ""}${a.name}`;
          const bubble = document.createElement("div");
          bubble.className =
            "pointer-events-none absolute left-0 top-0 max-w-[220px] rounded-2xl border border-zinc-200 bg-white px-3 py-1.5 text-xs leading-snug text-zinc-800 shadow-lg transition-[opacity,transform] duration-300";
          bubble.style.opacity = "0";
          overlay.appendChild(bubble);
          overlay.appendChild(label);

          const st0 = stationOf(lastToolRef.current[a.grant_id]);
          const [sx, sz] = STATIONS[a.zone][st0];
          group.position.set(sx + ((i % 3) - 1) * 0.7, 0, sz + 0.4);
          st.world.add(group);
          const c: Char = {
            agent: a, group, mixer, actions, current: "", headTop,
            target: group.position.clone(), station: st0,
            workUntil: 0, nextWander: performance.now() + 4000 + Math.random() * 6000,
            label, bubble, bubbleUntil: 0, queue: [],
          };
          play(c, "idle");
          st.chars.set(a.grant_id, c);
          // 模型載入前就到的動作補上對話框
          const pending = eventsRef.current.filter((e) => e.grant_id === a.grant_id).slice(-2);
          pending.forEach((e) => c.queue.push(e.text));
        })
        .catch(() => st.building.delete(a.grant_id));
    });
  }, [agents]);

  // 新動作 → 走到對應工作站、頭上冒對話框
  useEffect(() => {
    const st = stateRef.current;
    if (!st) return;
    for (const e of events) {
      if (e.id <= st.seenEvent) continue;
      st.seenEvent = e.id;
      const c = st.chars.get(e.grant_id);
      if (!c) continue;
      setTarget(c, stationOf(e.tool), e.grant_id);
      c.workUntil = performance.now() + 14000;
      c.nextWander = performance.now() + 22000;
      c.queue.push(e.text);
      if (c.queue.length > 4) c.queue.splice(0, c.queue.length - 4);
    }
  }, [events]);

  return (
    <div ref={wrapRef} className="relative h-full w-full overflow-hidden rounded-xl">
      <div ref={overlayRef} className="pointer-events-none absolute inset-0" />
    </div>
  );
}

function setTarget(c: Char, k: StationKey, gid: number) {
  const [x, z] = STATIONS[c.agent.zone][k];
  // 同一站好幾個人時錯開
  const off = ((gid * 37) % 5) - 2;
  c.station = k;
  c.target.set(x + off * 0.7, 0, z + 0.2 + (gid % 2) * 0.6);
}
