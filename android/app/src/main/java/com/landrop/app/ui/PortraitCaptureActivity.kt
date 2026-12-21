package com.landrop.app.ui

import com.journeyapps.barcodescanner.CaptureActivity

/**
 * Portrait-locked CaptureActivity for ZXing QR scanner (overrides ZXing's default sensorLandscape).
 */
class PortraitCaptureActivity : CaptureActivity()
