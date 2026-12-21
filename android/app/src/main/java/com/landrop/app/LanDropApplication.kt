package com.landrop.app

import android.app.Application
import com.landrop.app.controller.LanDropController

class LanDropApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        LanDropController.init(this)
    }
}
