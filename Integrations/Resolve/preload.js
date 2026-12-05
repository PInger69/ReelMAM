const { contextBridge, ipcRenderer } = require('electron');
contextBridge.exposeInMainWorld('strada', {
    list: () => ipcRenderer.invoke('list'),
    join: (link, initials) => ipcRenderer.invoke('join', link, initials),
    leave: () => ipcRenderer.invoke('leave'),
    preview: id => ipcRenderer.invoke('preview', id),
    import: ids => ipcRenderer.invoke('import', ids),
    reconnect: ids => ipcRenderer.invoke('reconnect', ids),
    verifyOriginal: ids => ipcRenderer.invoke('verifyOriginal', ids),
    syncReview: ids => ipcRenderer.invoke('syncReview', ids),
    buildCut: id => ipcRenderer.invoke('buildCut', id),
    preferMedia: mode => ipcRenderer.invoke('preferMedia', mode),
    exportCut: () => ipcRenderer.invoke('exportCut'),
});
