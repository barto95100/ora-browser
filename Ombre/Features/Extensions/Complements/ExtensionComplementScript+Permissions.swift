import Foundation

extension ExtensionComplementScript {
    /// `permissions.contains`, `request`, `remove` for the added APIs.
    static let permissionsPart = #"""
        // The permissions of these APIs: WebKit doesn't know them. And what
        // Ombre added to its copy (native messaging, for its own channel)
        // isn't the extension's: never granted to it, as before.
        const permissions = root.permissions;
        const hidden = new Set(Array.isArray(manifest.ombre_added_permissions) ? manifest.ombre_added_permissions : []);
        if (permissions) {
            const split = value => {
                const names = (value && value.permissions) || [];
                return {
                    added: names.filter(name => ours.has(name)),
                    hidden: names.filter(name => hidden.has(name)),
                    rest: Object.assign({}, value || {},
                        { permissions: names.filter(name => !ours.has(name) && !hidden.has(name)) })
                };
            };
            const original = {
                contains: permissions.contains && permissions.contains.bind(permissions),
                request: permissions.request && permissions.request.bind(permissions),
                remove: permissions.remove && permissions.remove.bind(permissions),
                getAll: permissions.getAll && permissions.getAll.bind(permissions)
            };
            const wrapped = method => (value, callback) => {
                const parts = split(value);
                if (!parts.added.length && !parts.hidden.length) return original[method](value, callback);
                if (parts.hidden.length && method !== "remove") return either(Promise.resolve(false), callback);
                const hasRest = parts.rest.permissions.length || (parts.rest.origins || []).length;
                const theirs = () => hasRest ? Promise.resolve(original[method](parts.rest)) : Promise.resolve(true);
                const ombres = () => parts.added.length
                    ? call("permissions", method, { permissions: parts.added }) : Promise.resolve(true);
                // All or nothing, as Chrome: Ombre's only once the rest is granted.
                const result = method === "request"
                    ? theirs().then(granted => granted ? ombres() : false)
                    : Promise.all([theirs(), ombres()]).then(([a, b]) => a && b);
                return either(result.then(value => !!value), callback);
            };
            for (const method of ["contains", "request", "remove"]) {
                if (!original[method]) continue;
                keep(permissions, method, wrapped(method));
            }
            if (original.getAll) {
                keep(permissions, "getAll", callback => either(Promise.resolve(original.getAll()).then(all => {
                    const names = ((all && all.permissions) || []).filter(name => !hidden.has(name));
                    return call("permissions", "granted", {}).then(granted =>
                        Object.assign({}, all, { permissions: names.concat(granted || []) }));
                }), callback));
            }
        }

    """#
}
