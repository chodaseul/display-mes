// config.js 로 복사해서 채운다. (공개 키라 화면에 노출돼도 되지만, DB에는 읽기 권한만 있다 · 003_dashboard_read.sql)
// Supabase → Project Settings → API Keys
window.DISPLAY_MES_CONFIG = {
  supabaseUrl: "https://houmgkzhrspdfcjgjlad.supabase.co",
  supabaseKey: "sb_publishable_m5GYKHIpGjSO0tml624Vug_2ih9C3Lc",          // Publishable key (sb_publishable_...) 또는 anon key
  refreshMs: 5000
};
