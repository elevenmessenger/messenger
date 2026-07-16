🤖 Reduced a rare case where opening a personal app (like To-do) on two
devices at nearly the same moment could create two copies of it — the app
now re-checks with the server right before creating one, instead of only
trusting what it already had loaded.
