/**
 * THE LAST OF FPL — Supabase Client Module (ESM)
 * Initializes the Supabase client for browser use.
 * Loaded on every page via shared runtime.
 */

const supabaseConfig = window.TLF_SUPABASE_CONFIG;
const SUPABASE_URL = supabaseConfig && supabaseConfig.url;
const SUPABASE_KEY = supabaseConfig && supabaseConfig.publishableKey;

let supabaseClient = null;
let initPromise = null;

/**
 * Initialize Supabase client
 * @returns {Promise<import('@supabase/supabase-js').SupabaseClient>}
 */
export async function initSupabaseClient() {
  if (supabaseClient) return supabaseClient;
  if (initPromise) return initPromise;

  if (!SUPABASE_URL || !SUPABASE_KEY) {
    const error = new Error("SUPABASE_CONFIG_MISSING");
    console.error('[TLF] Supabase config missing');
    window.dispatchEvent(new CustomEvent('tlf:supabase-error', { detail: error }));
    throw error;
  }

  // Dynamic import to avoid blocking initial paint
  initPromise = import('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm')
    .then(({ createClient }) => {
      supabaseClient = createClient(SUPABASE_URL, SUPABASE_KEY);
      // Expose globally for legacy compatibility
      window.supabaseClient = supabaseClient;
      console.log('[TLF] Supabase client initialized');
      return supabaseClient;
    })
    .catch(err => {
      initPromise = null;
      console.error('[TLF] Supabase init failed:', err);
      window.dispatchEvent(new CustomEvent('tlf:supabase-error', { detail: err }));
      throw err;
    });

  return initPromise;
}

/**
 * Get the initialized Supabase client
 * @returns {import('@supabase/supabase-js').SupabaseClient|null}
 */
export function getSupabaseClient() {
  return supabaseClient;
}

/**
 * Check if Supabase is available
 * @returns {boolean}
 */
export function isSupabaseReady() {
  return supabaseClient !== null;
}

// Auto-initialize on module load
initSupabaseClient().catch(err => {
  console.error('[TLF] Supabase init failed:', err);
  window.dispatchEvent(new CustomEvent('tlf:supabase-error', { detail: err }));
});

export default { initSupabaseClient, getSupabaseClient, isSupabaseReady };