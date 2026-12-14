package com.hiauhong.textsync

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Surface
import androidx.compose.ui.Modifier
import com.hiauhong.textsync.ui.TextSyncScreen
import com.hiauhong.textsync.ui.theme.TextsyncTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            TextsyncTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    TextSyncScreen()
                }
            }
        }
    }
}
