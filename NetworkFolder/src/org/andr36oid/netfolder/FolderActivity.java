package org.andr36oid.netfolder;

import android.app.Activity;
import android.os.Bundle;

import org.andr36oid.hints.HintBar;

/** Settings > Storage > Network folder. */
public class FolderActivity extends Activity {
    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        HintBar.attachDefault(this);
        if (getActionBar() != null) getActionBar().setDisplayHomeAsUpEnabled(true);
        if (state == null) {
            getFragmentManager().beginTransaction()
                    .replace(android.R.id.content, new FolderFragment()).commit();
        }
    }

    @Override
    public boolean onNavigateUp() {
        finish();
        return true;
    }
}
