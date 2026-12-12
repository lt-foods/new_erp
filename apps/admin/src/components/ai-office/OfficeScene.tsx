"use client";

// AI 辦公室的 3D 場景（three.js）。左邊商店、右邊倉庫；每個連上 MCP 的助理是一個小人，
// 依所屬區域在不同工作站之間走動，新動作會在頭上冒對話框。
//
// 資料都從 props 來（page.tsx 每幾秒輪詢 rpc_mcp_office），這裡只負責畫。
// 名牌與對話框用 HTML 疊在 canvas 上（中文字比 3D 文字清楚），每一格把頭頂座標投影到螢幕。

import { useEffect, useRef } from "react";
import * as THREE from "three";
import { OrbitControls } from "three/examples/jsm/controls/OrbitControls.js";

export type OfficeAgent = {
  grant_id: number;
  name: string;
  zone: "store" | "warehouse";
  store: string;
  look: Record<string, string>;
};

export type OfficeEvent = { id: number; grant_id: number; tool: string; text: string; ok: boolean; at: string };

type Props = {
  agents: OfficeAgent[];
  /** 新進來、要冒對話框的動作（依 id 遞增） */
  events: OfficeEvent[];
  /** 每位最近一次動作（決定初始站位） */
  lastTool: Record<number, string>;
};

// ------------------------------------------------------------------ 場地 --
const ROOM_W = 12;
const ROOM_D = 10;
const STORE_X = -ROOM_W / 2 - 0.25; // 商店中心
const WH_X = ROOM_W / 2 + 0.25; // 倉庫中心

type StationKey = "counter" | "line" | "shelf" | "desk" | "aid" | "lounge";

const STATIONS: Record<"store" | "warehouse", Record<StationKey, [number, number]>> = {
  store: {
    counter: [STORE_X - 2.5, 1.2],
    line: [STORE_X + 3.6, 2.6],
    shelf: [STORE_X - 3.4, -2.2],
    desk: [STORE_X + 2.6, -2.4],
    aid: [STORE_X + 0.2, -3.0],
    lounge: [STORE_X - 0.5, 3.2],
  },
  warehouse: {
    counter: [WH_X - 3.2, 2.4],
    line: [WH_X - 0.4, 3.0],
    shelf: [WH_X + 2.8, -1.6],
    desk: [WH_X - 3.0, -2.6],
    aid: [WH_X + 0.4, -3.0],
    lounge: [WH_X + 3.4, 3.0],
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

function mat(c: THREE.ColorRepresentation, opts: Partial<THREE.MeshStandardMaterialParameters> = {}) {
  return new THREE.MeshStandardMaterial({ color: c, roughness: 0.8, metalness: 0.05, ...opts });
}

function box(w: number, h: number, d: number, c: THREE.ColorRepresentation, x: number, y: number, z: number) {
  const m = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), mat(c));
  m.position.set(x, y, z);
  m.castShadow = true;
  m.receiveShadow = true;
  return m;
}

// 招牌用 canvas 畫字
function textPlane(text: string, w: number, h: number, bg: string, fg: string) {
  const cv = document.createElement("canvas");
  cv.width = 512;
  cv.height = Math.round((512 * h) / w);
  const ctx = cv.getContext("2d")!;
  ctx.fillStyle = bg;
  ctx.fillRect(0, 0, cv.width, cv.height);
  ctx.fillStyle = fg;
  ctx.font = `bold ${Math.round(cv.height * 0.55)}px "Noto Sans TC", "PingFang TC", sans-serif`;
  ctx.textAlign = "center";
  ctx.textBaseline = "middle";
  ctx.fillText(text, cv.width / 2, cv.height / 2 + 4);
  const tex = new THREE.CanvasTexture(cv);
  tex.colorSpace = THREE.SRGBColorSpace;
  return new THREE.Mesh(new THREE.PlaneGeometry(w, h), new THREE.MeshBasicMaterial({ map: tex }));
}

function buildRoom(scene: THREE.Object3D, cx: number, kind: "store" | "warehouse") {
  const g = new THREE.Group();
  const floor = new THREE.Mesh(
    new THREE.BoxGeometry(ROOM_W, 0.2, ROOM_D),
    mat(kind === "store" ? "#d9b48f" : "#9aa1a8"),
  );
  floor.position.set(cx, -0.1, 0);
  floor.receiveShadow = true;
  g.add(floor);

  // 地板花紋
  const tile = kind === "store" ? "#cfa57d" : "#8d949b";
  for (let i = -ROOM_W / 2 + 1; i < ROOM_W / 2; i += 2) {
    const s = box(0.04, 0.01, ROOM_D, tile, cx + i, 0.005, 0);
    s.castShadow = false;
    g.add(s);
  }

  const wallC = kind === "store" ? "#f6e7d0" : "#c9ced3";
  g.add(box(ROOM_W, 2.4, 0.2, wallC, cx, 1.2, -ROOM_D / 2)); // 後牆
  const sideX = kind === "store" ? cx - ROOM_W / 2 : cx + ROOM_W / 2;
  const side = box(0.2, 2.4, ROOM_D, wallC, sideX, 1.2, 0); // 外側牆
  side.userData.outerWall = kind;
  g.add(side);

  const sign = textPlane(kind === "store" ? "🛒 商店" : "📦 倉庫", 3.2, 0.8, kind === "store" ? "#e76f51" : "#264653", "#fff");
  sign.position.set(cx, 2.95, -ROOM_D / 2);
  g.add(sign);

  const S = STATIONS[kind];
  if (kind === "store") {
    // 櫃台＋收銀機
    g.add(box(2.6, 1, 0.9, "#8d5a3b", S.counter[0], 0.5, S.counter[1] - 0.9));
    g.add(box(0.6, 0.35, 0.45, "#333", S.counter[0] + 0.6, 1.18, S.counter[1] - 0.9));
    // 取貨架（袋子）
    g.add(box(2.2, 1.6, 0.6, "#a47148", STORE_X - 4.6, 0.8, 1.8));
    for (let i = 0; i < 4; i++) g.add(box(0.4, 0.4, 0.4, PALETTE[i], STORE_X - 5.3 + i * 0.48, 1.8, 1.8));
    // 商品貨架
    for (let r = 0; r < 2; r++) {
      const x = S.shelf[0] - 1 + r * 2.2;
      g.add(box(1.8, 1.8, 0.5, "#b07d56", x, 0.9, S.shelf[1] - 1.2));
      for (let i = 0; i < 4; i++)
        for (let j = 0; j < 2; j++)
          g.add(box(0.32, 0.32, 0.32, PALETTE[(i + j + r) % PALETTE.length], x - 0.6 + i * 0.4, 0.5 + j * 0.7, S.shelf[1] - 1.05));
    }
    // 冰箱
    g.add(box(1, 2, 0.8, "#dfe7ec", STORE_X + 5.2, 1, -3.8));
    g.add(box(0.9, 1.6, 0.02, "#a8dadc", STORE_X + 5.2, 1.1, -3.39));
  } else {
    // 高貨架＋紙箱
    for (let r = 0; r < 3; r++) {
      const z = S.shelf[1] - 1.6 + r * 1.9;
      g.add(box(0.15, 2.4, 1.4, "#e76f51", WH_X + 4.6, 1.2, z));
      g.add(box(0.15, 2.4, 1.4, "#e76f51", WH_X + 3.4, 1.2, z));
      for (let lv = 0; lv < 3; lv++) {
        g.add(box(1.3, 0.06, 1.4, "#555", WH_X + 4.0, 0.3 + lv * 0.8, z));
        g.add(box(0.5, 0.45, 0.5, "#c8a27a", WH_X + 3.75, 0.58 + lv * 0.8, z - 0.3));
        g.add(box(0.5, 0.45, 0.5, "#b8915f", WH_X + 4.25, 0.58 + lv * 0.8, z + 0.3));
      }
    }
    // 棧板
    for (let i = 0; i < 2; i++) {
      g.add(box(1.2, 0.15, 1.2, "#8b6b4a", WH_X - 0.6 + i * 1.6, 0.08, 0.6));
      g.add(box(1, 0.8, 1, "#c8a27a", WH_X - 0.6 + i * 1.6, 0.55, 0.6));
    }
    // 收貨台
    g.add(box(2.4, 0.9, 0.9, "#6c757d", S.counter[0], 0.45, S.counter[1] - 0.9));
  }

  // 共用：辦公桌＋電腦
  g.add(box(1.8, 0.8, 0.9, "#6b4f3a", S.desk[0], 0.4, S.desk[1] - 0.9));
  g.add(box(0.8, 0.5, 0.06, "#222", S.desk[0], 1.1, S.desk[1] - 1.15));
  g.add(box(0.76, 0.44, 0.01, "#4cc9f0", S.desk[0], 1.1, S.desk[1] - 1.11));
  // 互助板
  const board = textPlane("🤝 互助板", 2, 1.2, "#fff3b0", "#6d4c41");
  board.position.set(S.aid[0], 1.4, -ROOM_D / 2 + 0.12);
  g.add(board);
  // LINE 手機站
  g.add(box(0.5, 1.1, 0.5, "#555", S.line[0], 0.55, S.line[1] - 0.7));
  g.add(box(0.36, 0.6, 0.06, "#06c755", S.line[0], 1.4, S.line[1] - 0.7));
  // 休息區：沙發＋盆栽
  g.add(box(1.8, 0.45, 0.8, kind === "store" ? "#e9c46a" : "#8ecae6", S.lounge[0], 0.22, S.lounge[1] + 0.9));
  g.add(box(1.8, 0.6, 0.2, kind === "store" ? "#e0b04f" : "#7ab8d6", S.lounge[0], 0.6, S.lounge[1] + 1.25));
  const pot = new THREE.Mesh(new THREE.CylinderGeometry(0.25, 0.2, 0.4, 12), mat("#bc6c25"));
  pot.position.set(S.lounge[0] + 1.4, 0.2, S.lounge[1] + 1);
  g.add(pot);
  const leaf = new THREE.Mesh(new THREE.SphereGeometry(0.45, 12, 10), mat("#2d6a4f"));
  leaf.position.set(S.lounge[0] + 1.4, 0.8, S.lounge[1] + 1);
  leaf.castShadow = true;
  g.add(leaf);

  scene.add(g);
}

// ------------------------------------------------------------------ 角色 --
type Char = {
  agent: OfficeAgent;
  group: THREE.Group;
  body: THREE.Object3D;
  target: THREE.Vector3;
  station: StationKey;
  workUntil: number;
  nextWander: number;
  phase: number;
  label: HTMLDivElement;
  bubble: HTMLDivElement;
  bubbleUntil: number;
  queue: string[];
};

function buildCharacter(a: OfficeAgent): { group: THREE.Group; body: THREE.Object3D } {
  const L = a.look ?? {};
  const base = PALETTE[a.grant_id % PALETTE.length];
  const skin = color(L.body_color, L.shape === "vegetable" ? "#7fb069" : L.shape === "robot" ? "#adb5bd" : "#f2d4b0");
  const outfit = color(L.outfit_color, base);
  const shape = L.shape ?? "human";

  const group = new THREE.Group();
  const body = new THREE.Group();
  group.add(body);

  let headY = 1.15;
  let headR = 0.3;
  const add = (geo: THREE.BufferGeometry, c: THREE.ColorRepresentation, x: number, y: number, z: number) => {
    const m = new THREE.Mesh(geo, mat(c));
    m.position.set(x, y, z);
    m.castShadow = true;
    body.add(m);
    return m;
  };

  switch (shape) {
    case "round":
    case "blob": {
      const b = add(new THREE.SphereGeometry(0.5, 20, 16), skin, 0, 0.5, 0);
      if (shape === "blob") b.scale.set(1.1, 0.8, 1.1);
      add(new THREE.CylinderGeometry(0.42, 0.45, 0.18, 20), outfit, 0, 0.32, 0);
      headY = 0.62;
      headR = 0.45;
      break;
    }
    case "tall":
      add(new THREE.CapsuleGeometry(0.22, 0.9, 6, 14), outfit, 0, 0.7, 0);
      add(new THREE.SphereGeometry(0.26, 18, 14), skin, 0, 1.5, 0);
      headY = 1.5;
      headR = 0.26;
      break;
    case "robot":
      add(new THREE.BoxGeometry(0.6, 0.7, 0.45), outfit, 0, 0.55, 0);
      add(new THREE.BoxGeometry(0.5, 0.42, 0.42), skin, 0, 1.15, 0);
      add(new THREE.CylinderGeometry(0.02, 0.02, 0.25, 6), "#333", 0, 1.48, 0);
      add(new THREE.SphereGeometry(0.06, 8, 8), "#ef233c", 0, 1.62, 0);
      headY = 1.15;
      headR = 0.25;
      break;
    case "vegetable":
    case "fruit": {
      if (shape === "vegetable") {
        add(new THREE.CapsuleGeometry(0.32, 0.8, 8, 16), skin, 0, 0.72, 0);
        headY = 1.05;
        headR = 0.32;
      } else {
        add(new THREE.SphereGeometry(0.5, 20, 16), skin, 0, 0.55, 0);
        headY = 0.7;
        headR = 0.48;
      }
      add(new THREE.CylinderGeometry(0.3, 0.34, 0.35, 16), outfit, 0, shape === "vegetable" ? 0.45 : 0.25, 0);
      break;
    }
    case "animal":
      add(new THREE.CapsuleGeometry(0.28, 0.45, 6, 14), outfit, 0, 0.5, 0);
      add(new THREE.SphereGeometry(0.33, 18, 14), skin, 0, 1.12, 0);
      add(new THREE.ConeGeometry(0.1, 0.22, 10), skin, -0.18, 1.45, 0);
      add(new THREE.ConeGeometry(0.1, 0.22, 10), skin, 0.18, 1.45, 0);
      headY = 1.12;
      headR = 0.33;
      break;
    default: // human
      add(new THREE.CapsuleGeometry(0.26, 0.5, 6, 14), outfit, 0, 0.52, 0);
      add(new THREE.SphereGeometry(0.3, 18, 14), skin, 0, 1.15, 0);
  }

  // 眼睛（正面 +z）
  const eyeZ = headR * 0.92;
  add(new THREE.SphereGeometry(0.045, 8, 8), "#1b1b1b", -headR * 0.35, headY + 0.03, eyeZ);
  add(new THREE.SphereGeometry(0.045, 8, 8), "#1b1b1b", headR * 0.35, headY + 0.03, eyeZ);
  add(new THREE.SphereGeometry(0.04, 8, 8), "#ff8fa3", -headR * 0.55, headY - 0.08, eyeZ * 0.9).scale.set(1.3, 0.7, 0.5);
  add(new THREE.SphereGeometry(0.04, 8, 8), "#ff8fa3", headR * 0.55, headY - 0.08, eyeZ * 0.9).scale.set(1.3, 0.7, 0.5);

  const hatC = color(L.hat_color, "#222");
  const top = headY + headR;
  switch (L.hat) {
    case "cap":
      add(new THREE.SphereGeometry(headR * 1.02, 16, 10, 0, Math.PI * 2, 0, Math.PI / 2), hatC, 0, headY + headR * 0.1, 0);
      add(new THREE.BoxGeometry(headR * 1.2, 0.04, headR * 0.9), hatC, 0, headY + headR * 0.12, headR * 0.8);
      break;
    case "bucket":
      add(new THREE.CylinderGeometry(headR * 0.85, headR * 1.05, headR * 0.7, 18), hatC, 0, top - headR * 0.2, 0);
      add(new THREE.CylinderGeometry(headR * 1.45, headR * 1.45, 0.04, 22), hatC, 0, top - headR * 0.5, 0);
      break;
    case "beanie":
      add(new THREE.SphereGeometry(headR * 1.05, 16, 10, 0, Math.PI * 2, 0, Math.PI / 2), hatC, 0, headY + headR * 0.15, 0);
      add(new THREE.SphereGeometry(0.07, 8, 8), "#fff", 0, top + 0.12, 0);
      break;
    case "crown":
      add(new THREE.CylinderGeometry(headR * 0.7, headR * 0.7, 0.18, 6, 1, true), color(L.hat_color, "#ffd166"), 0, top + 0.05, 0);
      break;
    case "bow":
      add(new THREE.SphereGeometry(0.1, 10, 8), color(L.hat_color, "#ff4d6d"), -0.12, top, 0).scale.set(1.4, 0.8, 0.6);
      add(new THREE.SphereGeometry(0.1, 10, 8), color(L.hat_color, "#ff4d6d"), 0.12, top, 0).scale.set(1.4, 0.8, 0.6);
      break;
    case "leaf":
      add(new THREE.ConeGeometry(0.08, 0.3, 8), color(L.hat_color, "#2d6a4f"), 0, top + 0.1, 0).rotation.z = 0.4;
      break;
    case "ears":
      add(new THREE.SphereGeometry(0.1, 10, 8), color(L.hat_color, skin.getStyle()), -headR * 0.7, top - 0.05, 0);
      add(new THREE.SphereGeometry(0.1, 10, 8), color(L.hat_color, skin.getStyle()), headR * 0.7, top - 0.05, 0);
      break;
  }

  const accC = color(L.accessory_color, "#333");
  const neckY = headY - headR * 0.95;
  switch (L.accessory) {
    case "scarf":
      add(new THREE.TorusGeometry(headR * 0.78, 0.08, 8, 20), accC, 0, neckY, 0).rotation.x = Math.PI / 2;
      add(new THREE.BoxGeometry(0.12, 0.3, 0.06), accC, headR * 0.3, neckY - 0.18, headR * 0.7);
      break;
    case "glasses":
      add(new THREE.TorusGeometry(0.07, 0.015, 6, 14), accC, -headR * 0.35, headY + 0.03, eyeZ + 0.02);
      add(new THREE.TorusGeometry(0.07, 0.015, 6, 14), accC, headR * 0.35, headY + 0.03, eyeZ + 0.02);
      break;
    case "tie":
      add(new THREE.BoxGeometry(0.08, 0.3, 0.03), color(L.accessory_color, "#d62828"), 0, neckY - 0.22, headR * 0.85);
      break;
    case "headphones":
      add(new THREE.TorusGeometry(headR * 1.05, 0.03, 6, 20, Math.PI), accC, 0, headY, 0);
      add(new THREE.SphereGeometry(0.09, 10, 8), accC, -headR * 1.02, headY, 0);
      add(new THREE.SphereGeometry(0.09, 10, 8), accC, headR * 1.02, headY, 0);
      break;
    case "apron":
      add(new THREE.BoxGeometry(0.42, 0.45, 0.03), color(L.accessory_color, "#f1faee"), 0, 0.5, 0.3);
      break;
  }

  // 腳下的影子圈（區分是誰）
  const ring = new THREE.Mesh(
    new THREE.RingGeometry(0.42, 0.5, 24),
    new THREE.MeshBasicMaterial({ color: base, transparent: true, opacity: 0.7, side: THREE.DoubleSide }),
  );
  ring.rotation.x = -Math.PI / 2;
  ring.position.y = 0.01;
  group.add(ring);

  group.scale.setScalar(1.3);
  group.userData.headTop = (top + 0.35) * 1.3;
  return { group, body };
}

// ------------------------------------------------------------------ 元件 --
export default function OfficeScene({ agents, events, lastTool }: Props) {
  const wrapRef = useRef<HTMLDivElement>(null);
  const overlayRef = useRef<HTMLDivElement>(null);
  const stateRef = useRef<{
    scene: THREE.Object3D;
    chars: Map<number, Char>;
    seenEvent: number;
  } | null>(null);
  const lastToolRef = useRef(lastTool);
  useEffect(() => {
    lastToolRef.current = lastTool;
  }, [lastTool]);

  // 場景只建一次
  useEffect(() => {
    const wrap = wrapRef.current!;
    const overlay = overlayRef.current!;
    const renderer = new THREE.WebGLRenderer({ antialias: true });
    renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
    renderer.shadowMap.enabled = true;
    renderer.shadowMap.type = THREE.PCFSoftShadowMap;
    wrap.appendChild(renderer.domElement);

    const scene = new THREE.Scene();
    scene.background = new THREE.Color("#eef2f6");

    const camera = new THREE.OrthographicCamera(-10, 10, 10, -10, 0.1, 200);
    camera.position.set(14, 18, 20);
    camera.lookAt(0, 0, 0);

    const controls = new OrbitControls(camera, renderer.domElement);
    controls.enableDamping = true;
    controls.minZoom = 0.6;
    controls.maxZoom = 2.5;
    controls.maxPolarAngle = Math.PI / 2.4;
    controls.target.set(0, 0, 0);

    scene.add(new THREE.HemisphereLight("#ffffff", "#b9c2cc", 1.4));
    const sun = new THREE.DirectionalLight("#ffffff", 1.6);
    sun.position.set(8, 16, 10);
    sun.castShadow = true;
    sun.shadow.mapSize.set(2048, 2048);
    Object.assign(sun.shadow.camera, { left: -18, right: 18, top: 18, bottom: -18 });
    scene.add(sun);

    // 所有東西掛在 world 底下：直式畫面（手機）把整個辦公室轉 90°，商店 / 倉庫改成上下排
    const world = new THREE.Group();
    scene.add(world);
    buildRoom(world, STORE_X, "store");
    buildRoom(world, WH_X, "warehouse");
    // 中間隔間牆（留門口）
    world.add(box(0.25, 2.4, 3.6, "#d8dde2", 0, 1.2, -ROOM_D / 2 + 1.8));
    world.add(box(0.25, 2.4, 3.6, "#d8dde2", 0, 1.2, ROOM_D / 2 - 1.8));

    const chars = new Map<number, Char>();
    stateRef.current = { scene: world, chars, seenEvent: 0 };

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
      else camera.position.set(14, 18, 20);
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
        ["🛒 商店", new THREE.Vector3(STORE_X, 2.6, -ROOM_D / 2), "bg-orange-500"],
        ["📦 倉庫", new THREE.Vector3(WH_X, 2.6, -ROOM_D / 2), "bg-slate-700"],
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
        c.phase += dt * (dist > 0.05 ? 10 : 3);
        if (dist > 0.05) {
          const step = Math.min(dist, dt * 2.2);
          pos.addScaledVector(tmp.normalize(), step);
          c.group.rotation.y = THREE.MathUtils.lerp(c.group.rotation.y, Math.atan2(tmp.x, tmp.z), 0.2);
          c.body.position.y = Math.abs(Math.sin(c.phase)) * 0.12;
          c.body.rotation.z = Math.sin(c.phase) * 0.08;
        } else if (now < c.workUntil) {
          // 工作中：面向工作站、上下點頭
          c.group.rotation.y = THREE.MathUtils.lerp(c.group.rotation.y, Math.PI, 0.1);
          c.body.position.y = Math.abs(Math.sin(c.phase * 2)) * 0.05;
          c.body.rotation.z = Math.sin(c.phase * 2) * 0.05;
        } else {
          c.body.position.y = Math.sin(c.phase) * 0.02;
          c.body.rotation.z = 0;
          if (now > c.nextWander) {
            // 閒下來就在自己的區域晃晃
            const S = STATIONS[c.agent.zone];
            const keys = Object.keys(S) as StationKey[];
            const k = keys[Math.floor(Math.random() * keys.length)];
            setTarget(c, k, gid);
            c.nextWander = now + 9000 + Math.random() * 9000;
          }
        }

        // 名牌與對話框
        c.group.getWorldPosition(tmp);
        tmp.y += (c.group.userData.headTop as number) + c.body.position.y;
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
      scene.traverse((o) => {
        const m = o as THREE.Mesh;
        if (m.geometry) m.geometry.dispose();
        const mt = m.material as THREE.Material | THREE.Material[] | undefined;
        if (Array.isArray(mt)) mt.forEach((x) => x.dispose());
        else mt?.dispose();
      });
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
        st.scene.remove(c.group);
        c.label.remove();
        c.bubble.remove();
        st.chars.delete(gid);
      }
    });

    agents.forEach((a, i) => {
      if (st.chars.has(a.grant_id)) return;
      const { group, body } = buildCharacter(a);
      const label = document.createElement("div");
      label.className =
        "pointer-events-none absolute left-0 top-0 whitespace-nowrap rounded-full bg-white/90 px-2 py-0.5 text-[11px] font-medium text-zinc-800 shadow";
      label.textContent = `${a.look?.emoji ? a.look.emoji + " " : ""}${a.name}`;
      label.title = a.store;
      const bubble = document.createElement("div");
      bubble.className =
        "pointer-events-none absolute left-0 top-0 max-w-[220px] rounded-2xl border border-zinc-200 bg-white px-3 py-1.5 text-xs leading-snug text-zinc-800 shadow-lg transition-[opacity,transform] duration-300";
      bubble.style.opacity = "0";
      overlay.appendChild(bubble);
      overlay.appendChild(label);

      const st0 = stationOf(lastToolRef.current[a.grant_id]);
      const [sx, sz] = STATIONS[a.zone][st0];
      group.position.set(sx + ((i % 3) - 1) * 0.7, 0, sz + 0.4);
      st.scene.add(group);
      const c: Char = {
        agent: a, group, body, target: group.position.clone(), station: st0,
        workUntil: 0, nextWander: performance.now() + 4000 + Math.random() * 6000, phase: Math.random() * 6,
        label, bubble, bubbleUntil: 0, queue: [],
      };
      st.chars.set(a.grant_id, c);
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
      c.workUntil = performance.now() + 12000;
      c.nextWander = performance.now() + 20000;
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
  c.target.set(x + off * 0.45, 0, z + 0.2 + (gid % 2) * 0.35);
}
