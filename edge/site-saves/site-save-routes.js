(() => {
  'use strict';

  const writeMethods = new Set(['POST', 'PUT', 'PATCH', 'DELETE']);
  const savePaths = [
    /^\/api\/punishments(?:\/[a-f0-9-]+)?$/i,
    /^\/api\/roles\/(?:assign|revoke)$/,
    /^\/api\/exams\/(?:private|captain|attestation)\/(?:start|step|submit)$/,
    /^\/api\/exams\/admin\/(?:private|captain|attestation|questions(?:\/[a-f0-9-]+)?|attempts\/[a-f0-9-]+)$/i,
    /^\/api\/portal\/(?:quests|battle-pass)\/[^?#]+$/,
    /^\/api\/portal\/suggestions$/,
    /^\/api\/portal\/profile\/(?:details|vk|visit|range|bonus\/[^/?#]+(?:\/[^/?#]+)?)$/,
    /^\/api\/portal\/admin\/(?:registrations\/review|site-versions|personnel-files|homepage-panel(?:\/binder)?|binder|binder-guides\/[^/]+|handbook\/[^/]+|news(?:\/categories)?|range\/(?:settings|prizes(?:\/[a-f0-9-]+)?)|bonus\/(?:config|status|prize)|leadership\/(?!avatar$|forum-avatar$)[a-z0-9_]+|chiefs\/(?:LSPD|SFPD|LVPD)(?:\/activity)?|users\/[a-z0-9_.-]+\/(?:vk|archive))$/i
  ];
  const readyImagePaths = new Set(['/api/portal/admin/leadership/avatar','/api/portal/admin/range/upload']);
  const renderOnly = new Set([
    '/api/portal/battle-pass/heartbeat',
    '/api/portal/battle-pass/prize-image'
  ]);

  globalThis.PoliceSiteSaveRoutes = (method, path) => {
    if (readyImagePaths.has(path)) return method === 'POST';
    return writeMethods.has(method) && !renderOnly.has(path) &&
    !/\/(?:image|upload|avatar|forum-avatar)$/i.test(path) &&
    savePaths.some(pattern => pattern.test(path));
  };
})();
