namespace Ciellos.Test.Tooling;

using Microsoft.Finance.GeneralLedger.Setup;
using Microsoft.Finance.VAT.Setup;
using Microsoft.Foundation.NoSeries;
using Microsoft.Foundation.UOM;
using Microsoft.Inventory.Item;
using Microsoft.Inventory.Location;
using Microsoft.Inventory.Posting;
using Microsoft.Inventory.Requisition;
using Microsoft.Purchases.Vendor;

codeunit 99053 "BCPT MRP Data Generator"
{
    trigger OnRun()
    var
        Setup: Record "BCPT Data Gen. Setup";
        MRPItemList: List of [Code[20]];
        VendorList: List of [Code[20]];
        MaxQtyTarget: Integer;
    begin
        Setup := Setup.GetOrCreate();

        if Setup."Start from Scratch" then begin
            Setup.ResetProgress();
            Setup := Setup.GetOrCreate();
        end;

        BCPTMRPItemNoSeriesCode := EnsureMRPItemNoSeries();
        LoadVendors(VendorList);
        LastLocationUsed := ResolveLocation(Setup."MRP SKU Location Code");

        // Reload items from a prior run so an interrupted run resumes instead of duplicating
        LoadMRPItemsFromDB('MRP-ITEM-', MRPItemList);

        // Continue the vendor round-robin where a prior run left off
        if VendorList.Count() > 0 then
            VendorIdx := MRPItemList.Count() mod VendorList.Count();

        // Split is by global running index, computed from the configured total — stays exact on resume
        MaxQtyTarget := Round(Setup."No. of MRP Items" * Setup."% Maximum Qty. Items" / 100, 1);

        GenerateMRPItems(
            Setup."No. of MRP Items" - MRPItemList.Count(),
            MaxQtyTarget,
            Setup."MRP Reorder Point",
            Setup."MRP Maximum Inventory",
            VendorList,
            MRPItemList);

        GenerateSKUs(MRPItemList, LastLocationUsed);
    end;

    var
        BCPTMRPItemNoSeriesCode: Code[20];
        VendorIdx: Integer;
        LastLocationUsed: Code[10];

    // Exposes the location the run actually used, so the page can report it
    procedure GetLastLocationUsed(): Code[10]
    begin
        exit(LastLocationUsed);
    end;

    // Creates a dedicated No. Series for MRP items so numbers never collide with existing items
    local procedure EnsureMRPItemNoSeries(): Code[20]
    var
        NoSeries: Record "No. Series";
        NoSeriesLine: Record "No. Series Line";
        SeriesCode: Code[20];
    begin
        SeriesCode := 'MRP-ITEM';
        if NoSeries.Get(SeriesCode) then
            exit(SeriesCode);

        NoSeries.Code := SeriesCode;
        NoSeries.Description := 'TEST MRP Items';
        NoSeries.Insert(true);

        NoSeriesLine."Series Code" := SeriesCode;
        NoSeriesLine."Line No." := 10000;
        NoSeriesLine."Starting No." := 'MRP0000001';
        NoSeriesLine.Validate(Implementation, Enum::"No. Series Implementation"::Sequence);
        NoSeriesLine.Insert(true);
        Commit();

        exit(SeriesCode);
    end;

    // Resolves the SKU location: blank -> MAIN; if MAIN is missing, fall back to the first location
    local procedure ResolveLocation(LocationCode: Code[10]): Code[10]
    var
        Location: Record Location;
    begin
        if LocationCode = '' then
            LocationCode := 'MAIN';
        if Location.Get(LocationCode) then
            exit(LocationCode);
        if Location.FindFirst() then
            exit(Location.Code);
        exit(LocationCode);
    end;

    // Loads MRP item numbers created in a prior run, identified by Description prefix
    local procedure LoadMRPItemsFromDB(DescriptionPrefix: Text[30]; var ItemList: List of [Code[20]])
    var
        Item: Record Item;
    begin
        Item.SetFilter(Description, DescriptionPrefix + '*');
        if Item.FindSet() then
            repeat
                ItemList.Add(Item."No.");
            until Item.Next() = 0;
    end;

    local procedure SaveMRPItemProgress(Count: Integer)
    var
        Setup: Record "BCPT Data Gen. Setup";
    begin
        if Count <= 0 then
            exit;
        if not Setup.Get('') then
            exit;
        Setup."MRP Items Generated" += Count;
        Setup.Modify(true);
        Commit();
    end;

    local procedure SaveMRPSKUProgress(Count: Integer)
    var
        Setup: Record "BCPT Data Gen. Setup";
    begin
        if Count <= 0 then
            exit;
        if not Setup.Get('') then
            exit;
        Setup."MRP SKUs Generated" += Count;
        Setup.Modify(true);
        Commit();
    end;

    local procedure GetGenProdPostingGroup(): Code[20]
    var
        GeneralPostingSetup: Record "General Posting Setup";
    begin
        GeneralPostingSetup.SetFilter("Gen. Prod. Posting Group", '<>%1', '');
        GeneralPostingSetup.SetFilter("Sales Account", '<>%1', '');
        GeneralPostingSetup.SetFilter("COGS Account", '<>%1', '');
        GeneralPostingSetup.SetFilter("Inventory Adjmt. Account", '<>%1', '');
        if GeneralPostingSetup.FindFirst() then
            exit(GeneralPostingSetup."Gen. Prod. Posting Group");
    end;

    local procedure GetInventoryPostingGroup(): Code[20]
    var
        InventoryPostingSetup: Record "Inventory Posting Setup";
    begin
        InventoryPostingSetup.SetFilter("Inventory Account", '<>%1', '');
        InventoryPostingSetup.SetFilter("Location Code", '%1', '');
        if InventoryPostingSetup.FindFirst() then
            exit(InventoryPostingSetup."Invt. Posting Group Code");
    end;

    local procedure GetVATProdPostingGroup(): Code[20]
    var
        VATPostingSetup: Record "VAT Posting Setup";
    begin
        VATPostingSetup.SetFilter("VAT Prod. Posting Group", '<>%1', '');
        VATPostingSetup.SetFilter("VAT %", '<>%1', 0);
        VATPostingSetup.SetRange("VAT Calculation Type", VATPostingSetup."VAT Calculation Type"::"Normal VAT");
        if VATPostingSetup.FindFirst() then
            exit(VATPostingSetup."VAT Prod. Posting Group");
    end;

    // Loads all vendor numbers into a round-robin pool; creates a fallback vendor on a clean DB
    local procedure LoadVendors(var VendorList: List of [Code[20]])
    var
        Vendor: Record Vendor;
    begin
        Vendor.SetLoadFields("No.");
        if Vendor.FindSet() then
            repeat
                VendorList.Add(Vendor."No.");
            until Vendor.Next() = 0;

        if VendorList.Count() = 0 then
            VendorList.Add(CreateFallbackVendor());
    end;

    local procedure CreateFallbackVendor(): Code[20]
    var
        Vendor: Record Vendor;
    begin
        if Vendor.Get('TEST-VEND') then
            exit('TEST-VEND');

        Vendor.Init();
        Vendor."No." := 'TEST-VEND';
        Vendor.Insert(true);
        Vendor.Validate(Name, 'TEST Data Gen Vendor');
        Vendor.Modify(true);
        Commit();

        exit('TEST-VEND');
    end;

    // Returns the next vendor in round-robin order, wrapping at the end of the pool
    local procedure NextVendor(var VendorList: List of [Code[20]]): Code[20]
    var
        VendorNo: Code[20];
    begin
        VendorIdx += 1;
        if VendorIdx > VendorList.Count() then
            VendorIdx := 1;
        VendorList.Get(VendorIdx, VendorNo);
        exit(VendorNo);
    end;

    // Creates MRP-ready items: first MaxQtyTarget items (by global index) get Maximum Qty.,
    // the remainder get Lot-for-Lot. Resumable via the 'MRP-ITEM-' Description anchor.
    local procedure GenerateMRPItems(Count: Integer; MaxQtyTarget: Integer; ReorderPoint: Decimal; MaxInventory: Decimal; var VendorList: List of [Code[20]]; var ItemList: List of [Code[20]])
    var
        Item: Record Item;
        UnitOfMeasure: Record "Unit of Measure";
        ItemUnitOfMeasure: Record "Item Unit of Measure";
        NoSeriesSingle: Codeunit "No. Series";
        GenProdPostingGroup: Code[20];
        InvPostingGroup: Code[20];
        VATProdPostingGroup: Code[20];
        StartIdx: Integer;
        GlobalIdx: Integer;
        i: Integer;
    begin
        if Count <= 0 then
            exit;

        UnitOfMeasure.FindFirst();
        GenProdPostingGroup := GetGenProdPostingGroup();
        InvPostingGroup := GetInventoryPostingGroup();
        VATProdPostingGroup := GetVATProdPostingGroup();

        // Continue the global index where a prior run left off
        StartIdx := ItemList.Count() + 1;

        for i := 1 to Count do begin
            GlobalIdx := StartIdx + i - 1;

            Item.Init();
            Item."No." := NoSeriesSingle.GetNextNo(BCPTMRPItemNoSeriesCode, WorkDate(), true);
            Item.Insert(true);

            ItemUnitOfMeasure.Init();
            ItemUnitOfMeasure.Validate("Item No.", Item."No.");
            ItemUnitOfMeasure.Validate(Code, UnitOfMeasure.Code);
            ItemUnitOfMeasure.Validate("Qty. per Unit of Measure", 1);
            ItemUnitOfMeasure.Insert(true);

            Item.Validate(Description, 'MRP-ITEM-' + Format(GlobalIdx));
            Item.Validate("Base Unit of Measure", UnitOfMeasure.Code);
            Item.Validate("Gen. Prod. Posting Group", GenProdPostingGroup);
            Item.Validate("Inventory Posting Group", InvPostingGroup);
            Item.Validate("VAT Prod. Posting Group", VATProdPostingGroup);
            Item.Validate("Vendor No.", NextVendor(VendorList));

            // All MRP items are purchase-replenished (they carry a Vendor No. for purchase planning)
            Item.Validate("Replenishment System", Item."Replenishment System"::Purchase);

            if GlobalIdx <= MaxQtyTarget then begin
                Item.Validate("Reordering Policy", Item."Reordering Policy"::"Maximum Qty.");
                Item.Validate("Reorder Point", ReorderPoint);
                Item.Validate("Maximum Inventory", MaxInventory);
            end else
                Item.Validate("Reordering Policy", Item."Reordering Policy"::"Lot-for-Lot");

            Item.Modify(true);
            ItemList.Add(Item."No.");

            if i mod 100 = 0 then begin
                SaveMRPItemProgress(100);
                Commit();
            end;
        end;

        // Save any remainder not covered by the mod-100 checkpoints
        SaveMRPItemProgress(Count mod 100);
        Commit();
    end;

    // Creates one Stockkeeping Unit per item at the given location and mirrors the item's
    // planning parameters onto the SKU (Approach A). Idempotent: skips SKUs that already exist.
    local procedure GenerateSKUs(var ItemList: List of [Code[20]]; LocationCode: Code[10])
    var
        Item: Record Item;
        SKU: Record "Stockkeeping Unit";
        ItemNo: Code[20];
        Created: Integer;
    begin
        if ItemList.Count() = 0 then
            exit;

        foreach ItemNo in ItemList do begin
            // Stockkeeping Unit PK order: Location Code, Item No., Variant Code
            if SKU.Get(LocationCode, ItemNo, '') then
                continue;
            if not Item.Get(ItemNo) then
                continue;

            SKU.Init();
            SKU.Validate("Location Code", LocationCode);
            SKU.Validate("Item No.", ItemNo);
            SKU.Validate("Variant Code", '');
            SKU.Insert(true);

            SKU.Validate("Replenishment System", Item."Replenishment System");
            SKU.Validate("Vendor No.", Item."Vendor No.");
            SKU.Validate("Reordering Policy", Item."Reordering Policy");
            SKU.Validate("Reorder Point", Item."Reorder Point");
            SKU.Validate("Maximum Inventory", Item."Maximum Inventory");
            SKU.Modify(true);

            Created += 1;
            if Created mod 100 = 0 then begin
                SaveMRPSKUProgress(100);
                Commit();
            end;
        end;

        // Save the remainder of newly created SKUs
        SaveMRPSKUProgress(Created mod 100);
        Commit();
    end;
}
