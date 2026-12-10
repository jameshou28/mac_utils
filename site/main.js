// The hero notch: opens into one of the app's banners, holds it, closes, moves on.
// Hovering holds the current banner (as in the app); a hidden tab pauses it.
// Reduced motion: stays open and swaps banners with a crossfade, more slowly.
(() => {
  const island = document.querySelector(".island");
  if (!island) return;
  const banners = [...island.querySelectorAll(".banner")];
  const still = matchMedia("(prefers-reduced-motion: reduce)");
  let index = -1, timer = 0;

  const wait = (ms) => { clearTimeout(timer); timer = setTimeout(tick, ms); };
  const show = (i) => {
    index = i;
    banners.forEach((b, k) => b.classList.toggle("on", k === i));
    island.style.setProperty("--open-w", `${Math.ceil(banners[i].offsetWidth) + 8}px`);  // content-sized, like the real island
    island.classList.add("open");
  };

  function tick() {
    if (document.hidden || island.matches(":hover")) return wait(1000);
    const next = (index + 1) % banners.length;
    if (still.matches) { show(next); return wait(5000); }
    if (island.classList.contains("open")) {
      island.classList.remove("open");
      banners[index].classList.remove("on");
      return wait(1100);
    }
    show(next);
    wait(3400);
  }

  document.addEventListener("visibilitychange", () => { if (!document.hidden) wait(600); });
  wait(still.matches ? 0 : 900);  // let the page settle, then open
})();
