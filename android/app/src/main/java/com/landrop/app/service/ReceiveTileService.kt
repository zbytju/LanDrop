package com.landrop.app.service

import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import com.landrop.app.controller.LanDropController

class ReceiveTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        refreshTile()
    }

    override fun onClick() {
        super.onClick()
        LanDropController.shared.toggleReceivingService()
        refreshTile()
    }

    private fun refreshTile() {
        val tile = qsTile ?: return
        val running = LanDropController.shared.isReceivingEnabled.value
        tile.state = if (running) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.label = "LanDrop 接收"
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            tile.subtitle = if (running) "等待接收中" else "已关闭"
        }
        tile.updateTile()
    }
}
