// The notch in the menu bar behaves like the real island: closed until you point at it (or tap it on a touch screen),
// then it opens into one of the app's banners and steps through them while you stay. On load it shows one banner,
// the way a finished agent would. Reduced motion: the same, with instant size changes.
(() => {
  const island = document.querySelector(".island");
  if (!island) return;
  const banners = [...island.querySelectorAll(".banner")];
  let index = -1, cycle = 0, closer = 0;

  const show = (i) => {
    index = i;
    banners.forEach((b, k) => b.classList.toggle("on", k === i));
    island.style.setProperty("--open-w", `${Math.ceil(banners[i].offsetWidth) + 8}px`);  // content-sized, like the real island
    island.classList.add("open");
  };
  const close = () => {
    clearInterval(cycle); clearTimeout(closer);
    island.classList.remove("open");
    banners.forEach(b => b.classList.remove("on"));
  };
  const open = () => {
    clearTimeout(closer);
    if (island.classList.contains("open")) return;
    show((index + 1) % banners.length);
    clearInterval(cycle);
    cycle = setInterval(() => show((index + 1) % banners.length), 2800);
  };

  island.addEventListener("pointerenter", e => { if (e.pointerType === "mouse") open(); });
  island.addEventListener("pointerleave", e => { if (e.pointerType === "mouse") closer = setTimeout(close, 350); });
  island.addEventListener("pointerup", e => {  // touch and pen: tap to open or close (a mouse already opened it on hover)
    if (e.pointerType !== "mouse") island.classList.contains("open") ? close() : open();
  });
  document.addEventListener("pointerdown", e => { if (!island.contains(e.target)) close(); });
  document.addEventListener("visibilitychange", () => { if (document.hidden) close(); });

  // one banner on arrival, then back to a notch
  setTimeout(() => { if (!island.classList.contains("open")) { show(0); closer = setTimeout(close, 3400); } }, 900);
})();
