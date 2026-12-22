package com.rstar.skillfixture;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.TextView;

/**
 * Synthetic OCR fixture page. Text views use raw-pixel bounds so the
 * uiautomator XML bounds stay deterministic regardless of display density.
 */
public class OcrDemoActivity extends Activity {
    // text, left, top, right, bottom (raw pixels)
    public static final Object[][] LAB_LINES = new Object[][] {
        {"\u8d26\u5355\u8be6\u60c5", 40, 40, 460, 100},
        {"\u91d1\u989d", 40, 140, 160, 200},
        {"45.60", 40, 240, 280, 300},
        {"\u5546\u6237", 40, 340, 160, 400},
        {"SYNTHETIC-OCR-MERCHANT-001", 40, 440, 760, 500},
        {"\u8ba2\u5355\u53f7", 40, 540, 200, 600},
        {"SYNTH-LAB-OCR-0001", 40, 640, 660, 700},
        {"\u65f6\u95f4", 40, 740, 160, 800},
        {"2026-01-03 04:05:06", 40, 840, 560, 900}
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.WHITE);
        for (Object[] entry : LAB_LINES) {
            String value = (String) entry[0];
            int left = (Integer) entry[1];
            int top = (Integer) entry[2];
            int right = (Integer) entry[3];
            int bottom = (Integer) entry[4];
            TextView view = new TextView(this);
            view.setText(value);
            view.setTextColor(Color.BLACK);
            view.setTextSize(TypedValue.COMPLEX_UNIT_PX, 34.0f);
            view.setSingleLine(true);
            view.setGravity(Gravity.CENTER_VERTICAL);
            FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(
                right - left,
                bottom - top
            );
            params.leftMargin = left;
            params.topMargin = top;
            root.addView(view, params);
        }
        setContentView(root);
    }
}
