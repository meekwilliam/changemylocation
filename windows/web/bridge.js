// connects the page to the app's rust commands in src/main.rs, which call the same engine as the mac app
const { invoke } = window.__TAURI__.core;

window.bridge = {
  phones: () => invoke("phones"),
  away_phones: () => invoke("away_phones"),
  spots: () => invoke("spots"),
  set_up_away: (udid, address) => invoke("set_up_away", { udid, address }),
  forget_away: (udid) => invoke("forget_away", { udid }),
  set: (udid, lat, lon, name) => invoke("set", { udid, lat, lon, name }),
  clear: (udid) => invoke("clear", { udid }),
  plan_route: (stops, travel) => invoke("plan_route", { stops, travel }),
  start_route: (udid, points, speed, name) => invoke("start_route", { udid, points, speed, name }),
  wander: (udid, lat, lon, radius, name) => invoke("wander", { udid, lat, lon, radius, name }),
  pause: (udid, points) => invoke("pause", { udid, points }),
  resume: (udid) => invoke("resume", { udid }),
  reveal_developer_mode: (udid) => invoke("reveal_developer_mode", { udid }),
  search: (query) => invoke("search", { query }),
  describe: (lat, lon) => invoke("describe", { lat, lon }),
  update: () => invoke("update"),
  install_update: () => invoke("install_update"),
  open: (url) => invoke("open_page", { url }),
};
