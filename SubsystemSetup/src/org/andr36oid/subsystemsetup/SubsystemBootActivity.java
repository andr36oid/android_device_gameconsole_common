package org.andr36oid.subsystemsetup;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;

public class SubsystemBootActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        startActivity(new Intent(this,SubsystemSetupActivity.class).putExtra("containers",true));
        finish();
    }

    @Override
    public boolean onNavigateUp() {
        finish();
        return true;
    }
}
