package dev.auracam.aura

import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels

class MainActivity : ComponentActivity() {
    private val vm: MainViewModel by viewModels()
    private var demoReceiver: android.content.BroadcastReceiver? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Demo.setUp(this)
        demoReceiver = Demo.register(this)
        // 撮影中にスリープしないように
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContent { AuraCamScreen(vm) }
    }

    override fun onDestroy() {
        demoReceiver?.let(::unregisterReceiver)
        super.onDestroy()
    }
}
