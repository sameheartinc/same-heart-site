"use client";

import { useEffect, useRef, useState } from "react";
import { usePathname } from "next/navigation";
import WidgetFrame from "./WidgetFrame";

// A small, corner-anchored "now playing" card (iHeartRadio's 24/7 News
// station) that lives in the root layout so it survives client-side
// navigation between the hub, the galaxy, and the Commons -- Next's App
// Router keeps a layout-level component mounted across route changes as
// long as it isn't conditionally unmounted, so this hides itself with CSS
// (display: none) on the two pages it shouldn't appear on, rather than
// returning null, which would tear the iframe down and restart it.
//
// The frame/skin mechanics live in components/WidgetFrame.tsx -- this
// component only owns positioning and its own content (the iframe).
// Skinning here is necessarily frame-only: the iframe's contents (play
// button, track title, artwork) are iHeartRadio's own cross-origin page
// and can't be styled or scripted from here, full stop.
//
// Draggable (Rob, Dec 2026: "move the signal... slide it around to
// anywhere on the screen") -- grabbing the header area (anything that
// isn't the Skins button or the iframe itself, both of which need their
// own clicks/drags to keep working) lets it be dropped anywhere in the
// viewport. The chosen spot is remembered per-browser in localStorage
// (not synced anywhere -- purely a local convenience, same posture as
// WidgetFrame's own skin choice) so it stays put across reloads. Starts
// at the original default (14px, 14px) until a saved position exists or
// the person drags it once.
const HIDDEN_PATHS = ["/", "/login"];
const POSITION_STORAGE_KEY = "same-heart-widget-pos";
const WIDGET_WIDTH = 220;
const WIDGET_HEIGHT_ESTIMATE = 72; // header bar + 52px iframe, for clamping

function clamp(value: number, min: number, max: number) {
  return Math.min(Math.max(value, min), max);
}

export default function GlobalPlayer() {
  const pathname = usePathname();
  const hidden = HIDDEN_PATHS.includes(pathname);

  const [pos, setPos] = useState<{ top: number; left: number } | null>(null);
  const [dragging, setDragging] = useState(false);
  const wrapRef = useRef<HTMLDivElement | null>(null);
  const dragStateRef = useRef<{ startX: number; startY: number; startTop: number; startLeft: number } | null>(null);

  // Read any saved position after mount (not during render, so server
  // and first client render still agree and avoid a hydration warning --
  // same pattern WidgetFrame uses for its saved skin).
  useEffect(() => {
    try {
      const saved = window.localStorage.getItem(POSITION_STORAGE_KEY);
      if (saved) {
        const parsed = JSON.parse(saved);
        if (typeof parsed?.top === "number" && typeof parsed?.left === "number") {
          setPos({
            top: clamp(parsed.top, 8, window.innerHeight - WIDGET_HEIGHT_ESTIMATE - 8),
            left: clamp(parsed.left, 8, window.innerWidth - WIDGET_WIDTH - 8),
          });
        }
      }
    } catch {
      /* localStorage can throw in some private-browsing contexts -- the
         default top-left position is a perfectly fine fallback. */
    }
  }, []);

  function handlePointerDown(e: React.PointerEvent<HTMLDivElement>) {
    // Don't start a drag from the Skins button or its popover, or from
    // inside the iframe -- the iframe is cross-origin, so pointer events
    // over it never actually reach us anyway, but the header/button
    // check matters: without it, every click on "Skins" would also
    // register as a (zero-distance, harmless, but needless) drag.
    const target = e.target as HTMLElement;
    if (target.closest("button")) return;
    if (!wrapRef.current) return;

    const rect = wrapRef.current.getBoundingClientRect();
    dragStateRef.current = {
      startX: e.clientX,
      startY: e.clientY,
      startTop: rect.top,
      startLeft: rect.left,
    };
    setDragging(true);
    e.currentTarget.setPointerCapture(e.pointerId);
  }

  function handlePointerMove(e: React.PointerEvent<HTMLDivElement>) {
    if (!dragStateRef.current) return;
    const { startX, startY, startTop, startLeft } = dragStateRef.current;
    const nextTop = clamp(startTop + (e.clientY - startY), 8, window.innerHeight - WIDGET_HEIGHT_ESTIMATE - 8);
    const nextLeft = clamp(startLeft + (e.clientX - startX), 8, window.innerWidth - WIDGET_WIDTH - 8);
    setPos({ top: nextTop, left: nextLeft });
  }

  function handlePointerUp(e: React.PointerEvent<HTMLDivElement>) {
    if (!dragStateRef.current) return;
    dragStateRef.current = null;
    setDragging(false);
    try {
      e.currentTarget.releasePointerCapture(e.pointerId);
    } catch {
      /* already released -- nothing to do */
    }
    setPos((current) => {
      if (current) {
        try {
          window.localStorage.setItem(POSITION_STORAGE_KEY, JSON.stringify(current));
        } catch {
          /* the dropped position just won't survive a reload -- not
             worth surfacing an error for. */
        }
      }
      return current;
    });
  }

  return (
    <div
      ref={wrapRef}
      onPointerDown={handlePointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      style={{
        display: hidden ? "none" : "block",
        position: "fixed",
        top: pos ? `${pos.top}px` : "14px",
        left: pos ? `${pos.left}px` : "14px",
        zIndex: 400,
        width: `${WIDGET_WIDTH}px`,
        cursor: dragging ? "grabbing" : "grab",
        touchAction: "none",
      }}
    >
      <WidgetFrame storageKey="same-heart-widget-skin">
        <iframe
          src="https://www.iheart.com/live/iheartradio-247-news-6043/?embed=true"
          title="iHeartRadio 24/7 News"
          width="220"
          height={52}
          style={{ border: "none", display: "block", pointerEvents: dragging ? "none" : "auto" }}
          allow="autoplay; encrypted-media"
        />
      </WidgetFrame>
    </div>
  );
}
