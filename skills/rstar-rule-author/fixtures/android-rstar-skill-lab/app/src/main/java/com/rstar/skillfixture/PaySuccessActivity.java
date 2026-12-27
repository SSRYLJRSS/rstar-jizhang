package com.rstar.skillfixture;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.util.TypedValue;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * Synthetic a11y fixture page. All text is fixed and obviously synthetic;
 * scenarios.v1.json locks the exact text order.
 */
public class PaySuccessActivity extends Activity {
    public static final String[] LAB_TEXTS = new String[] {
        "SYNTHETIC-A11Y-ANCHOR",
        "\u652f\u4ed8\u6210\u529f",
        "\u91d1\u989d",
        "12.34",
        "\u5546\u6237",
        "SYNTHETIC-MERCHANT-001",
        "\u8ba2\u5355\u53f7",
        "SYNTH-LAB-0001",
        "\u65f6\u95f4",
        "2026-01-02 10:30:00",
        "\u652f\u4ed8\u6e20\u9053:SYNTHETIC-CHANNEL-001"
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.WHITE);
        for (String value : LAB_TEXTS) {
            TextView view = new TextView(this);
            view.setText(value);
            view.setTextColor(Color.BLACK);
            view.setTextSize(TypedValue.COMPLEX_UNIT_PX, 40.0f);
            view.setPadding(24, 12, 24, 12);
            root.addView(
                view,
                new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                )
            );
        }
        setContentView(root);
    }
}
