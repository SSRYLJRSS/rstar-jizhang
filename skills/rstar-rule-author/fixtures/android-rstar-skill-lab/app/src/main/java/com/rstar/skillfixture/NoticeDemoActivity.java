package com.rstar.skillfixture;

import android.app.Activity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.graphics.Color;
import android.os.Build;
import android.os.Bundle;
import android.widget.TextView;

/**
 * Synthetic notice fixture. Starting this activity posts one fixed
 * notification whose title/body are locked by scenarios.v1.json.
 */
public class NoticeDemoActivity extends Activity {
    public static final String CHANNEL_ID = "rstar-skill-lab-synthetic";
    public static final int NOTIFICATION_ID = 9401;
    public static final String NOTICE_TITLE = "88.80";
    public static final String NOTICE_BODY =
        "\u652f\u4ed8\u6210\u529f \u8ba2\u5355\u53f7:SYNTH-LAB-NOTICE-0001";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        TextView view = new TextView(this);
        view.setText("SYNTHETIC-NOTICE-TRIGGERED");
        view.setTextColor(Color.BLACK);
        view.setBackgroundColor(Color.WHITE);
        setContentView(view);

        NotificationManager manager =
            (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                "Rstar Skill Lab Synthetic",
                NotificationManager.IMPORTANCE_DEFAULT
            );
            channel.setDescription("Synthetic fixture notifications only");
            manager.createNotificationChannel(channel);
        }
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= 26) {
            builder = new Notification.Builder(this, CHANNEL_ID);
        } else {
            builder = new Notification.Builder(this);
        }
        builder.setSmallIcon(R.drawable.ic_lab)
            .setContentTitle(NOTICE_TITLE)
            .setContentText(NOTICE_BODY)
            .setStyle(new Notification.BigTextStyle().bigText(NOTICE_BODY))
            .setOnlyAlertOnce(true)
            .setAutoCancel(false);
        manager.notify(NOTIFICATION_ID, builder.build());
    }
}
