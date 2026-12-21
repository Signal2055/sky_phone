-- Encrypted private messenger. The id is distinct from the retired stock
-- DarkChat app so the two can never register under the same route.
SkyPhoneApps.RegisterManifest("darkchat-secure", {
    schemaVersion = 1,
    id = "darkchat-secure",
    name = "DarkChat",
    description = "Private, device-sealed messages between accepted contacts only. The relay stores ciphertext and routing metadata; content never leaves your device unsealed.",
    developer = "Unverified collective",
    category = "social",
    defaultInstalled = false,
    removable = true,
    entry = "web/index.html",
    orientation = "portrait",
    permissions = { "device.storage" },
    store = { inAppStore = true, size = 2, rating = 5 },
    version = "1.0.0",
})

SkyPhoneApps.RegisterManifest("deepweb", {
    schemaVersion = 1,
    id = "deepweb",
    name = "Deepweb",
    description = "An open anonymous live room. Anyone can read or post; public transmissions are logged under server-generated pseudonymous IDs.",
    developer = "Unverified collective",
    category = "social",
    defaultInstalled = false,
    removable = true,
    entry = "web/index.html",
    orientation = "portrait",
    permissions = { "app.open" },
    store = { inAppStore = true, size = 1, rating = 4 },
    version = "1.0.0",
})
