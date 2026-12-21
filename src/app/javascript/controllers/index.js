// Import and register all your controllers from the importmap under controllers/*
import { Application } from "@hotwired/stimulus"

console.log('Starting Stimulus application...')
const application = Application.start()

// Configure Stimulus development experience
application.debug = true
window.Stimulus   = application

console.log('Stimulus application started:', application)

import DropdownController from "controllers/dropdown_controller"
application.register("dropdown", DropdownController)
console.log('Dropdown controller registered')

// Manually register all controllers since we're not using stimulus-loading
import TestController from "controllers/test_controller"
application.register("test", TestController)
console.log('Test controller registered')

import VisualizationController from "controllers/visualization_controller"
application.register("visualization", VisualizationController)
console.log('Visualization controller registered')

import RangeSliderController from "controllers/range_slider_controller"
application.register("range-slider", RangeSliderController)
console.log('Range slider controller registered')

import NavDropdownController from "controllers/nav_dropdown_controller"
application.register("nav-dropdown", NavDropdownController)
console.log('Nav dropdown controller registered')

import SignOutIntentController from "controllers/sign_out_intent_controller"
application.register("sign-out-intent", SignOutIntentController)
console.log('Sign out intent controller registered')

import NavItemController from "controllers/nav_item_controller"
application.register("nav-item", NavItemController)
console.log('Nav item controller registered')

import FileUploadController from "controllers/file_upload_controller"
application.register("file-upload", FileUploadController)
console.log('File upload controller registered')

import OrganismSelectorController from "controllers/organism_selector_controller"
application.register("organism-selector", OrganismSelectorController)
console.log('Organism selector controller registered')

import ProjectCreationController from "controllers/project_creation_controller"
application.register("project-creation", ProjectCreationController)
console.log('Project creation controller registered')

import ParsingStatusController from "controllers/parsing_status_controller"
application.register("parsing-status", ParsingStatusController)
console.log('Parsing status controller registered')

import StepSelectorController from "controllers/step_selector_controller"
application.register("step-selector", StepSelectorController)
console.log('Step selector controller registered')

import RestartStepController from "controllers/restart_step_controller"
application.register("restart-step", RestartStepController)
console.log('Restart step controller registered')

import ResetParsingController from "controllers/reset_parsing_controller"
application.register("reset-parsing", ResetParsingController)
console.log('Reset parsing controller registered')

import RestartRunController from "controllers/restart_run_controller"
application.register("restart-run", RestartRunController)
console.log('Restart run controller registered')

import StopRunController from "controllers/stop_run_controller"
application.register("stop-run", StopRunController)
console.log('Stop run controller registered')

import ParsingTimerController from "controllers/parsing_timer_controller"
application.register("parsing-timer", ParsingTimerController)
console.log('Parsing timer controller registered')

import QueuePositionController from "controllers/queue_position_controller"
application.register("queue-position", QueuePositionController)
console.log('Queue position controller registered')

import CellFilteringController from "controllers/cell_filtering_controller"
application.register("cell-filtering", CellFilteringController)
console.log('Cell filtering controller registered')

import CellFilteringMetadataController from "controllers/cell_filtering_metadata_controller"
application.register("cell-filtering-metadata", CellFilteringMetadataController)
console.log('Cell filtering metadata controller registered')

import FormReqController from "controllers/form_req_controller"
application.register("form-req", FormReqController)
console.log('Form req controller registered')

import SlideInFormController from "controllers/slide_in_form_controller"
application.register("slide-in-form", SlideInFormController)
console.log('Slide in form controller registered')

import DeleteRunController from "controllers/delete_run_controller"
application.register("delete-run", DeleteRunController)
console.log('Delete run controller registered')

import DeleteAllRunsController from "controllers/delete_all_runs_controller"
application.register("delete-all-runs", DeleteAllRunsController)
console.log('Delete all runs controller registered')

import InputDataSelectorController from "controllers/input_data_selector_controller"
application.register("input-data-selector", InputDataSelectorController)
console.log('Input data selector controller registered')

import GeneSetItemSelectorController from "controllers/gene_set_item_selector_controller"
application.register("gene-set-item-selector", GeneSetItemSelectorController)
console.log('Gene set item selector controller registered')

import RunTimerController from "controllers/run_timer_controller"
application.register("run-timer", RunTimerController)
console.log('Run timer controller registered')

import RunParamsToggleController from "controllers/run_params_toggle_controller"
application.register("run-params-toggle", RunParamsToggleController)
console.log('Run params toggle controller registered')

import MobileMenuController from "controllers/mobile_menu_controller"
application.register("mobile-menu", MobileMenuController)
console.log('Mobile menu controller registered')

import DataViewController from "controllers/data_view_controller"
application.register("data-view", DataViewController)
console.log('Data view controller registered')

import PipelineRunsController from "controllers/pipeline_runs_controller"
application.register("pipeline-runs", PipelineRunsController)
console.log('Pipeline runs controller registered')

import RunParamInfoController from "controllers/run_param_info_controller"
application.register("run-param-info", RunParamInfoController)
console.log('Run param info controller registered')

import FormAttrInfoController from "controllers/form_attr_info_controller"
application.register("form-attr-info", FormAttrInfoController)
console.log('Form attr info controller registered')

import RunSelectionController from "controllers/run_selection_controller"
application.register("run-selection", RunSelectionController)
console.log('Run selection controller registered')

import HeaderRunStatusController from "controllers/header_run_status_controller"
application.register("header-run-status", HeaderRunStatusController)
console.log('Header run status controller registered')

import MarkersRunStatusController from "controllers/markers_run_status_controller"
application.register("markers-run-status", MarkersRunStatusController)
console.log('Markers run status controller registered')

import ViewToggleController from "controllers/view_toggle_controller"
application.register("view-toggle", ViewToggleController)
console.log('View toggle controller registered')

import ProjectSelectionController from "controllers/project_selection_controller"
application.register("project-selection", ProjectSelectionController)
console.log('Project selection controller registered')

import DeleteProjectsController from "controllers/delete_projects_controller"
application.register("delete-projects", DeleteProjectsController)
console.log('Delete projects controller registered')

import IntegrateProjectsController from "controllers/integrate_projects_controller"
application.register("integrate-projects", IntegrateProjectsController)
console.log('Integrate projects controller registered')

console.log('Compliance validator controller registered')

import MetadataValidationController from "controllers/metadata_validation_controller"
application.register("metadata-validation", MetadataValidationController)
console.log('Metadata validation controller registered')

import PublicToggleController from "controllers/public_toggle_controller"
application.register("public-toggle", PublicToggleController)
console.log('Public toggle controller registered')

import ProjectTypeSettingsController from "controllers/project_type_settings_controller"
application.register("project-type-settings", ProjectTypeSettingsController)

console.log('Project type settings controller registered')

import TransferOwnershipController from "controllers/transfer_ownership_controller"
application.register("transfer-ownership", TransferOwnershipController)
console.log('Transfer ownership controller registered')

import ComplianceFixController from "controllers/compliance_fix_controller"
application.register("compliance-fix", ComplianceFixController)
console.log('Compliance fix controller registered')

import IsolatedComplianceController from "controllers/isolated_compliance_controller"
application.register("isolated-compliance", IsolatedComplianceController)

import ComplianceShareLinkController from "controllers/compliance_share_link_controller"
application.register("compliance-share-link", ComplianceShareLinkController)

import DnaAccessibilityUploadController from "controllers/dna_accessibility_upload_controller"
application.register("dna-accessibility-upload", DnaAccessibilityUploadController)

import DnaAccessibilityCardController from "controllers/dna_accessibility_card_controller"
application.register("dna-accessibility-card", DnaAccessibilityCardController)

import ComplianceCheckReportController from "controllers/compliance_check_report_controller"
application.register("compliance-check-report", ComplianceCheckReportController)

import ExpandableWarningsController from "controllers/expandable_warnings_controller"
application.register("expandable-warnings", ExpandableWarningsController)
console.log('Isolated compliance controller registered')

import CloneOverlayController from "controllers/clone_overlay_controller"
application.register("clone-overlay", CloneOverlayController)
console.log('Clone overlay controller registered')

import CatalogImportController from "controllers/catalog_import_controller"
application.register("catalog-import", CatalogImportController)

import CatalogNObsRangeController from "controllers/catalog_n_obs_range_controller"
application.register("catalog-n-obs-range", CatalogNObsRangeController)

import CatalogFiltersController from "controllers/catalog_filters_controller"
application.register("catalog-filters", CatalogFiltersController)

import CloneStatusController from "controllers/clone_status_controller"
application.register("clone-status", CloneStatusController)

import DeFilterController from "controllers/de_filter_controller"
application.register("de-filter", DeFilterController)
console.log('DE filter controller registered')

import GeFilterController from "controllers/ge_filter_controller"
application.register("ge-filter", GeFilterController)
console.log('GE filter controller registered')

import UnarchiveStatusController from "controllers/unarchive_status_controller"
application.register("unarchive-status", UnarchiveStatusController)
console.log('Unarchive status controller registered')

import ArchivingStatusController from "controllers/archiving_status_controller"
application.register("archiving-status", ArchivingStatusController)

import PublicationProgressController from "controllers/publication_progress_controller"
application.register("publication-progress", PublicationProgressController)
console.log('Archiving status controller registered')

import IntegrationStatusController from "controllers/integration_status_controller"
application.register("integration-status", IntegrationStatusController)

import CountdownController from "controllers/countdown_controller"
application.register("countdown", CountdownController)
console.log('Countdown controller registered')

import SearchFormController from "controllers/search_form_controller"
application.register("search-form", SearchFormController)
console.log('Search form controller registered')

import SearchRunStatusController from "controllers/search_run_status_controller"
application.register("search-run-status", SearchRunStatusController)
console.log('Search run status controller registered')

import SearchProjectsRefreshController from "controllers/search_projects_refresh_controller"
application.register("search-projects-refresh", SearchProjectsRefreshController)
console.log('Search projects refresh controller registered')

import SearchTermsModalController from "controllers/search_terms_modal_controller"
application.register("search-terms-modal", SearchTermsModalController)
console.log('Search terms modal controller registered')

import SortableListController from "controllers/sortable_list_controller"
application.register("sortable-list", SortableListController)
console.log('Sortable list controller registered')

import GuidedTourPlayerController from "controllers/guided_tour_player_controller"
application.register("guided-tour-player", GuidedTourPlayerController)
console.log('Guided tour player controller registered')

import ComplianceNavHintController from "controllers/compliance_nav_hint_controller"
application.register("compliance-nav-hint", ComplianceNavHintController)
console.log('Compliance nav hint controller registered')

import TableRowFilterController from "controllers/table_row_filter_controller"
application.register("table-row-filter", TableRowFilterController)
console.log('Table row filter controller registered')

import DoubletCallingController from "controllers/doublet_calling_controller"
application.register("doublet-calling", DoubletCallingController)
console.log('Doublet calling controller registered')

import PlotlyFigureController from "controllers/plotly_figure_controller"
application.register("plotly-figure", PlotlyFigureController)

import MethodScalabilityController from "controllers/method_scalability_controller"
application.register("method-scalability", MethodScalabilityController)

import JackstrawPlotController from "controllers/jackstraw_plot_controller"
application.register("jackstraw-plot", JackstrawPlotController)

import ConfirmDeleteController from "controllers/confirm_delete_controller"
application.register("confirm-delete", ConfirmDeleteController)
console.log('Confirm delete controller registered')

import AnnotationsPageController from "controllers/annotations_page_controller"
application.register("annotations-page", AnnotationsPageController)
console.log('Annotations page controller registered')

import AnnotDownloadController from "controllers/annot_download_controller"
application.register("annot-download", AnnotDownloadController)

import LoomDownloadsController from "controllers/loom_downloads_controller"
application.register("loom-downloads", LoomDownloadsController)
console.log('Loom downloads controller registered')

import HeatmapController from "controllers/heatmap_controller"
application.register("heatmap", HeatmapController)
console.log('Heatmap controller registered')

import NewsItemFormController from "controllers/news_item_form_controller"
application.register("news-item-form", NewsItemFormController)
console.log('News item form controller registered')

import NewsWelcomeCardController from "controllers/news_welcome_card_controller"
application.register("news-welcome-card", NewsWelcomeCardController)
console.log('News welcome card controller registered')

import NewsWelcomeCarouselController from "controllers/news_welcome_carousel_controller"
application.register("news-welcome-carousel", NewsWelcomeCarouselController)
console.log('News welcome carousel controller registered')

import NewsHighlightController from "controllers/news_highlight_controller"
application.register("news-highlight", NewsHighlightController)
console.log('News highlight controller registered')

import NewsFilterController from "controllers/news_filter_controller"
application.register("news-filter", NewsFilterController)
console.log('News filter controller registered')

import OpenImportMetadataController from "controllers/open_import_metadata_controller"
application.register("open-import-metadata", OpenImportMetadataController)

// Log all registered controllers
console.log('Registered controllers:', Object.keys(application.router.modulesByIdentifier))

// Step loading is now fully owned by step_selector_controller.