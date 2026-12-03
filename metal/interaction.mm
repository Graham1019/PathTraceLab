#include "interaction.hpp"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>
#include <array>
#include <iterator>
#include <utility>

namespace {
const std::array<std::string,3> scenes{"cornell","gallery","lab"};
constexpr std::array<pt::Integrator,3> estimators{pt::Integrator::Bsdf,pt::Integrator::Nee,pt::Integrator::Mis};
constexpr std::array<pt::Accel,3> accelerators{pt::Accel::Brute,pt::Accel::Equal,pt::Accel::Sah};

template<class Choices, class Item>
NSInteger index_of(const Choices& choices, const Item& item) {
    const auto it=std::find(choices.begin(),choices.end(),item);
    return it==choices.end() ? -1 : std::distance(choices.begin(),it);
}
} // namespace

@interface PTInteractionPanel : NSPanel {
@public
    pt::metal::InteractionActions actions;
    NSPopUpButton *sceneMenu, *estimatorMenu, *accelMenu;
    NSSlider *roughnessSlider, *exposureSlider;
    NSTextField *roughnessLabel, *exposureLabel, *statusField;
    NSButton *pauseButton;
}
- (void)performEdit:(NSControl*)sender;
@end

@implementation PTInteractionPanel
- (void)performEdit:(NSControl*)sender {
    if (sender==sceneMenu && sceneMenu.indexOfSelectedItem>=0)
        actions.scene(scenes.at(size_t(sceneMenu.indexOfSelectedItem)));
    else if (sender==estimatorMenu && estimatorMenu.indexOfSelectedItem>=0)
        actions.estimator(estimators.at(size_t(estimatorMenu.indexOfSelectedItem)));
    else if (sender==accelMenu && accelMenu.indexOfSelectedItem>=0)
        actions.accel(accelerators.at(size_t(accelMenu.indexOfSelectedItem)));
    else if (sender==roughnessSlider && roughnessSlider.enabled) actions.roughness(sender.doubleValue);
    else if (sender==exposureSlider) actions.exposure(sender.doubleValue);
    else if ([sender.identifier isEqualToString:@"pt.pause"]) actions.pause();
    else if ([sender.identifier isEqualToString:@"pt.reset"]) actions.reset();
    else if ([sender.identifier isEqualToString:@"pt.save"]) actions.save();
}
@end

namespace pt::metal {
namespace {
void add_control(PTInteractionPanel* panel, NSControl* widget, NSString* idString, NSString* label, NSRect frame) {
    widget.frame=frame;
    widget.identifier=idString;
    [widget setAccessibilityLabel:label];
    widget.target=panel;
    widget.action=@selector(performEdit:);
    [panel.contentView addSubview:widget];
}

NSTextField* label_at(PTInteractionPanel* panel, NSString* title, CGFloat y) {
    auto label=[NSTextField labelWithString:title];
    label.frame=NSMakeRect(14,y+4,104,20);
    [panel.contentView addSubview:label];
    return label;
}

NSPopUpButton* popup(PTInteractionPanel* panel, NSString* idString, NSString* label, NSArray<NSString*>* items, CGFloat y) {
    label_at(panel,label,y);
    auto menu=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [menu addItemsWithTitles:items];
    add_control(panel,menu,idString,label,NSMakeRect(116,y,130,27));
    return menu;
}

NSSlider* slider(PTInteractionPanel* panel, NSString* idString, NSString* title, double lo,double hi,CGFloat y) {
    auto control=[NSSlider sliderWithValue:lo minValue:lo maxValue:hi target:nil action:NULL];
    control.continuous=YES;
    add_control(panel,control,idString,title,NSMakeRect(117,y+2,126,23));
    return control;
}

NSButton* button(PTInteractionPanel* panel, NSString* idString, NSString* title, CGFloat x, CGFloat width) {
    auto item=[NSButton buttonWithTitle:title target:nil action:NULL];
    item.bezelStyle=NSBezelStylePush;
    add_control(panel,item,idString,title,NSMakeRect(x,65,width,28));
    return item;
}
} // namespace

NSPanel* make_controls(NSWindow* owner,const RenderSettings& s,double exposure,InteractionActions actions) {
    auto style=NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskNonactivatingPanel;
    auto panel=[[PTInteractionPanel alloc] initWithContentRect:NSMakeRect(0,0,258,289) styleMask:style
                                                   backing:NSBackingStoreBuffered defer:NO];
    panel.title=@"Render Controls";
    panel.releasedWhenClosed=NO;
    panel.becomesKeyOnlyIfNeeded=YES;
    panel.hidesOnDeactivate=YES;
    panel.worksWhenModal=NO;
    panel->actions=std::move(actions);
    panel->sceneMenu=popup(panel,@"pt.scene",@"Scene",@[@"Cornell",@"Gallery",@"Lab"],251);
    panel->estimatorMenu=popup(panel,@"pt.estimator",@"Estimator",@[@"BSDF-only",@"NEE",@"MIS"],217);
    panel->accelMenu=popup(panel,@"pt.accel",@"Traversal",@[@"Brute",@"Equal-count",@"SAH"],183);
    panel->roughnessLabel=label_at(panel,@"Roughness",145);
    panel->roughnessSlider=slider(panel,@"pt.roughness",@"Gallery copper roughness",0,1,145);
    panel->exposureLabel=label_at(panel,@"Exposure",112);
    panel->exposureSlider=slider(panel,@"pt.exposure",@"Exposure in EV",-8,8,112);
    panel->pauseButton=button(panel,@"pt.pause",@"Pause",10,74);
    button(panel,@"pt.reset",@"Reset",88,72).toolTip=@"Start a new Film at the current camera and settings";
    button(panel,@"pt.save",@"Save…",164,82).toolTip=@"Save displayed generation as PNG, linear PFM and JSON";
    auto field=[NSTextField wrappingLabelWithString:@""];
    field.frame=NSMakeRect(14,5,230,54);
    field.identifier=@"pt.status";
    [field setAccessibilityLabel:@"Render status"];
    field.maximumNumberOfLines=3;
    field.font=[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    [panel.contentView addSubview:field];
    panel->statusField=field;
    update_controls(panel,s,exposure,false,@"");
    const NSRect area=(owner.screen ?: NSScreen.mainScreen).visibleFrame;
    const CGFloat left=NSMinX(owner.frame)-NSWidth(panel.frame)-8;
    const CGFloat x=left>=NSMinX(area) ? left : std::clamp(NSMaxX(owner.frame)+8,NSMinX(area),
                                                std::max(NSMinX(area),NSMaxX(area)-NSWidth(panel.frame)));
    const CGFloat top=std::clamp(NSMaxY(owner.frame),std::min(NSMaxY(area),NSMinY(area)+NSHeight(panel.frame)),NSMaxY(area));
    [panel setFrameTopLeftPoint:NSMakePoint(x,top)];
    [owner addChildWindow:panel ordered:NSWindowAbove];
    [panel orderFront:nil];
    return panel;
}

void update_controls(NSPanel* p,const RenderSettings& s,double exposure,bool paused,NSString* status) {
    if (!p) return;
    auto panel=(PTInteractionPanel*)p;
    [panel->sceneMenu selectItemAtIndex:index_of(scenes,s.scene)];
    [panel->estimatorMenu selectItemAtIndex:index_of(estimators,s.integrator)];
    [panel->accelMenu selectItemAtIndex:index_of(accelerators,s.accel)];
    panel->roughnessSlider.enabled=s.scene=="gallery";
    panel->roughnessSlider.doubleValue=s.galleryRoughness;
    panel->roughnessLabel.textColor=panel->roughnessSlider.enabled ? NSColor.labelColor : NSColor.disabledControlTextColor;
    panel->roughnessLabel.stringValue=[NSString stringWithFormat:@"Roughness %.2f",s.galleryRoughness];
    panel->exposureSlider.doubleValue=exposure;
    panel->exposureLabel.stringValue=[NSString stringWithFormat:@"Exposure %+.1f",exposure];
    panel->pauseButton.title=paused ? @"Resume" : @"Pause";
    [panel->pauseButton setAccessibilityLabel:panel->pauseButton.title];
    if (![panel->statusField.stringValue isEqualToString:status]) panel->statusField.stringValue=status ?: @"";
}

void close_controls(NSPanel* p) {
    if (!p) return;
    auto panel=(PTInteractionPanel*)p;
    [panel orderOut:nil];
    [panel.parentWindow removeChildWindow:panel];
    [panel close];
    panel->actions={};
}

void choose_export(NSWindow* owner,std::function<void(const ExportPlan&)> callback) {
    NSSavePanel* save=[NSSavePanel savePanel];
    save.title=@"Save Film";
    save.nameFieldStringValue=@"render.png";
    save.allowedContentTypes=@[UTTypePNG];
    save.canCreateDirectories=YES;
    [save beginSheetModalForWindow:owner completionHandler:^(NSModalResponse result){
        if (result!=NSModalResponseOK || !save.URL) return;
        try {
            ExportPlan plan(save.URL.fileSystemRepresentation);
            const auto files=plan.conflicts();
            if (files.empty()) { callback(plan); return; }
            NSMutableArray<NSString*>* names=[NSMutableArray array];
            for (const auto& file : files) {
                const auto& name=file.native();
                [names addObject:[NSFileManager.defaultManager stringWithFileSystemRepresentation:name.c_str()
                                                                                           length:name.size()]];
            }
            NSAlert* alert=[[NSAlert alloc] init];
            alert.messageText=@"Replace existing export files?";
            alert.informativeText=[names componentsJoinedByString:@"\n"];
            [alert addButtonWithTitle:@"Cancel"];
            [alert addButtonWithTitle:@"Replace listed files"];
            [alert beginSheetModalForWindow:owner completionHandler:^(NSModalResponse reply) {
                plan.confirmOverwrite(reply==NSAlertSecondButtonReturn,callback);
            }];
        } catch (const std::exception& error) {
            NSAlert* alert=[[NSAlert alloc] init];
            alert.messageText=@"Cannot prepare export";
            alert.informativeText=[NSString stringWithUTF8String:error.what()] ?: @"Invalid output path";
            [alert beginSheetModalForWindow:owner completionHandler:nil];
        }
    }];
}
} // namespace pt::metal
