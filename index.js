// Host half: the browser bundle (lib/client.js) renders the credit UI.
// The host entry exists so the bundle patch can mount this package as a Cordis plugin.
export const name = 'workbuddy-credits'

export function apply() {
  // No host-side behavior is required for the credit display.
}
