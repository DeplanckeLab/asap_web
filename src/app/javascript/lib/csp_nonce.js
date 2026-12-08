// Nonce of the page's Content-Security-Policy (from <%= csp_meta_tag %>), for <script> elements
// created at runtime: without it, a script-src policy would block them. The nonce is stable for the
// browser session, so it also matches scripts in HTML fetched later (Turbo, partial reloads).
export function cspNonce() {
  return document.querySelector('meta[name="csp-nonce"]')?.content || ''
}

export function applyCspNonce(script) {
  const nonce = cspNonce()
  if (nonce) script.nonce = nonce
  return script
}
