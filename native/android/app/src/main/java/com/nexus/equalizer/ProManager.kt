package com.nexus.equalizer

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams

/**
 * NEXUS EQ Pro: 7 days with everything unlocked from the first launch, then the equalizer needs the
 * lifetime purchase [PRODUCT_ID] (one-time, Google Play). The "direct" (GitHub) build has no store and is
 * always unlocked for testers.
 */
class ProManager private constructor(private val context: Context) {
    companion object {
        const val PRODUCT_ID = "nexus_eq_pro"
        const val TRIAL_DAYS = 7
        private const val DAY_MS = 24L * 60 * 60 * 1000
        @Volatile private var instance: ProManager? = null
        fun get(ctx: Context): ProManager = instance ?: synchronized(this) { instance ?: ProManager(ctx.applicationContext).also { instance = it } }
    }

    private val prefs = context.getSharedPreferences("nexus_pro", Context.MODE_PRIVATE)
    @Volatile private var details: ProductDetails? = null
    @Volatile var owned: Boolean = prefs.getBoolean("owned", false)
        private set
    private var client: BillingClient? = null
    private var onChange: (() -> Unit)? = null

    init {
        if (prefs.getLong("trial_start", 0L) == 0L) prefs.edit().putLong("trial_start", System.currentTimeMillis()).apply()
    }

    private val trialStart get() = prefs.getLong("trial_start", System.currentTimeMillis())

    /** Days left in the free trial (0 when it is over). */
    fun trialDaysLeft(): Int {
        val left = TRIAL_DAYS * DAY_MS - (System.currentTimeMillis() - trialStart)
        return if (left <= 0) 0 else ((left + DAY_MS - 1) / DAY_MS).toInt()
    }

    fun entitled(): Boolean = !BuildConfig.PLAY_STORE || owned || trialDaysLeft() > 0

    fun price(): String = details?.oneTimePurchaseOfferDetails?.formattedPrice ?: "R$ 14,90"

    fun connect(listener: () -> Unit) {
        onChange = listener
        if (!BuildConfig.PLAY_STORE || client != null) return
        val c = BillingClient.newBuilder(context)
            .setListener { result, purchases -> if (result.responseCode == BillingClient.BillingResponseCode.OK) handle(purchases.orEmpty()) }
            .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
            .enableAutoServiceReconnection()
            .build()
        client = c
        c.startConnection(object : BillingClientStateListener {
            override fun onBillingSetupFinished(result: BillingResult) {
                if (result.responseCode != BillingClient.BillingResponseCode.OK) return
                queryDetails()
                restore(silent = true)
            }
            override fun onBillingServiceDisconnected() {}
        })
    }

    private fun queryDetails() {
        val params = QueryProductDetailsParams.newBuilder().setProductList(
            listOf(QueryProductDetailsParams.Product.newBuilder().setProductId(PRODUCT_ID).setProductType(BillingClient.ProductType.INAPP).build())
        ).build()
        client?.queryProductDetailsAsync(params) { result, list ->
            if (result.responseCode == BillingClient.BillingResponseCode.OK) details = list.productDetailsList.firstOrNull()
        }
    }

    /** Re-reads the purchases owned by the Google account (also restores after reinstalling). */
    fun restore(silent: Boolean = false, done: ((Boolean) -> Unit)? = null) {
        val c = client ?: run { done?.invoke(owned); return }
        c.queryPurchasesAsync(QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.INAPP).build()) { result, purchases ->
            if (result.responseCode == BillingClient.BillingResponseCode.OK) {
                val has = purchases.any { it.products.contains(PRODUCT_ID) && it.purchaseState == Purchase.PurchaseState.PURCHASED }
                if (has) handle(purchases) else if (!silent) setOwned(false)
            }
            done?.invoke(owned)
        }
    }

    private fun handle(purchases: List<Purchase>) {
        for (p in purchases) {
            if (!p.products.contains(PRODUCT_ID) || p.purchaseState != Purchase.PurchaseState.PURCHASED) continue
            setOwned(true)
            if (!p.isAcknowledged) {
                client?.acknowledgePurchase(AcknowledgePurchaseParams.newBuilder().setPurchaseToken(p.purchaseToken).build()) { }
            }
        }
    }

    private fun setOwned(value: Boolean) {
        if (owned == value) return
        owned = value
        prefs.edit().putBoolean("owned", value).apply()
        onChange?.invoke()
    }

    fun buy(activity: Activity): String? {
        val c = client ?: return "A Google Play não está disponível neste aparelho."
        val d = details ?: run { queryDetails(); return "Carregando a loja… tente de novo em alguns segundos." }
        val params = BillingFlowParams.newBuilder().setProductDetailsParamsList(
            listOf(BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(d).build())
        ).build()
        val r = c.launchBillingFlow(activity, params)
        return if (r.responseCode == BillingClient.BillingResponseCode.OK) null else "Não foi possível abrir a compra (${r.debugMessage})."
    }

    /** Native paywall shown when the trial is over and the user tries to turn the equalizer on. */
    fun showPaywall(activity: Activity) {
        if (activity.isFinishing) return
        AlertDialog.Builder(activity)
            .setTitle("NEXUS EQ Pro")
            .setMessage(
                "Seu teste grátis de $TRIAL_DAYS dias terminou.\n\n" +
                    "Libere o equalizador completo para sempre por ${price()}: pagamento único pelo Google Play, " +
                    "sem assinatura e sem anúncios."
            )
            .setPositiveButton("Liberar para sempre · ${price()}") { _, _ ->
                buy(activity)?.let { msg -> AlertDialog.Builder(activity).setMessage(msg).setPositiveButton("OK", null).show() }
            }
            .setNeutralButton("Já comprei: restaurar") { _, _ ->
                restore { has ->
                    activity.runOnUiThread {
                        AlertDialog.Builder(activity)
                            .setMessage(if (has) "Compra restaurada. Obrigado!" else "Nenhuma compra encontrada nesta conta Google.")
                            .setPositiveButton("OK", null).show()
                    }
                }
            }
            .setNegativeButton("Agora não", null)
            .show()
    }
}
