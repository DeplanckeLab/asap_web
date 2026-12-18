require 'open3'

class ReqsController < ApplicationController

  # Only create/destroy are used by the UI; the remaining scaffold actions are admin-only.
  before_action :authorize_admin, only: [:index, :show, :new, :edit, :update]
  before_action :set_project, only: [:create]
  before_action :authorize_req_project_analyze_access, only: [:create]
  before_action :set_req, only: [:show, :edit, :update, :destroy]

  # GET /reqs
  # GET /reqs.json
  def index
    @reqs = Req.all
  end

  # GET /reqs/1
  # GET /reqs/1.json
  def show
  end

  # GET /reqs/new
  def new
    @req = Req.new
  end

  # GET /reqs/1/edit
  def edit
  end

  def add_runs list_of_runs, h_attr_values, attr_name #, applied_combinatorial_run_attrs
    logger.debug("======== #{attr_name} ========")
    logger.debug("LIST_OF_RUNS_attrs: " + list_of_runs.map{|e| e[1]}.to_json)
    #    logger.debug("h_attr_values: " + h_attr_values.to_json)
    new_list_of_runs = []
    list_of_runs.each do |tmp_run|
      #    logger.debug("bla: " +  tmp_run.to_json)
      #    new_run = tmp_run[0].dup
      ### each value
      h_attr_values[attr_name].each do |attr|
        #        logger.debug("bli: " + attr.to_json)
        new_run = tmp_run[0].dup

        ### light version works otherwise uncomment the heavy version (using applied_combinatorial_run_attrs)
        new_h_attr_values = JSON.parse(new_run.attrs_json)
        #  new_h_attr_values = h_attr_values.dup
        #  h_tmp_attr = JSON.parse(new_run.attrs_json)
        #  applied_combinatorial_run_attrs.each do |applied_attr_name|
        #    new_h_attr_values[applied_attr_name]= h_tmp_attr[applied_attr_name]
        #  end
        new_h_attr_values[attr_name] = attr
        new_run.attrs_json = new_h_attr_values.to_json
        logger.debug("NEW_H_ATTR_VALUES: " + new_h_attr_values.to_json)
        new_list_of_runs.push([new_run, new_h_attr_values])
      end
    end
    logger.debug("new_LIST_OF_RUNS_attrs: " + new_list_of_runs.map{|e| e[1]}.to_json)
    #   logger.debug("NEW_LIST: #{attr_name} => #{new_list_of_runs.to_json}")
    return new_list_of_runs
  end

  def create_runs

    t = Time.now
    @req_duplicate_notice = nil

    project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')) + @project.user.id.to_s + @project.key
    
    ## create runs
    # {"input_matrix":{"run_id":"13","output_attr_name":"output_matrix"},"fit_model":"log"}
    h_attr_values = JSON.parse(@req.attrs_json)
    Basic.normalize_de_group_comp_complementary!(h_attr_values)
    all_against_compl = Basic.command_json_boolean_truthy?(h_attr_values['all_against_compl'])
    # When all-against-complementary is enabled, combinatorial runs require group_pairs.
    # Rebuild them from selected group categories when the UI payload omits them.
    if all_against_compl
      group_pairs = h_attr_values['group_pairs']
      if group_pairs.blank?
        categories = []
        groups = h_attr_values['groups']
        if groups.is_a?(Array) && groups.first.is_a?(Hash)
          raw_categories = groups.first['categories']
          if raw_categories.is_a?(Hash)
            categories = raw_categories.keys.map { |k| k.to_s.strip }.reject(&:blank?).sort
          end
        end
        h_attr_values = h_attr_values.dup
        h_attr_values['group_pairs'] = categories.map { |group_name| [group_name, ''] } if categories.any?
      end
    end
    @std_method = @req.std_method
    @step = @req.step
    h_version = @project
    @h_attrs = {}

    @h_data_classes = {}
    DataClass.all.map{|dc| @h_data_classes[dc.id] = dc}

    # The form greys these methods out and blocks submit once the prediction is shown; checked again here, since a form
    # can be sent before its prediction arrives (Basic.method_availability: input size, RAM / time limits).
    if @std_method
      nber_cols = Basic.input_matrix_nber_cols_from_attrs_or_payload(h_attr_values)
      nber_cols = @project.nber_cols.to_i if nber_cols <= 0
      nber_rows = Basic.input_matrix_nber_rows_from_attrs_or_payload(h_attr_values)
      nber_rows = @project.nber_rows.to_i if nber_rows <= 0
      pred_cols = Basic.apply_preview_to_predict_nber_cols(nber_cols, @std_method, h_attr_values)
      pred = RunResourcePrediction.predict(@std_method.id, version_id: @project.version_id, nber_rows: nber_rows,
                                           nber_cols: pred_cols)
      availability = Basic.method_availability(@std_method, project: @project, nber_cols: nber_cols, nber_rows: nber_rows,
                                               prediction: pred)
      unless availability[:open]
        msg = availability[:messages].join(' ')
        respond_to do |format|
          format.html { redirect_to project_path(@project.key), alert: msg }
          format.json { render json: { error: msg }, status: :unprocessable_entity }
        end
        return
      end
    end
    
    puts "Elapsed time 1:" + (Time.now-t).to_s

    if @std_method and @step
      
      @h_cmd_params = JSON.parse(@step.command_json)
      #     logger.debug("blou:" + @h_cmd_params.to_json)
      
      tmp_h = JSON.parse(@std_method.command_json)
      tmp_h.each_key do |k|
        @h_cmd_params[k] = tmp_h[k]
      end

      h_res = Basic.get_std_method_attrs(@std_method, @step)
      @h_attrs = h_res[:h_attrs]
      @h_global_params = h_res[:h_global_params]
      Basic.ensure_de_cell_universe_attrs_and_layout!(@step, @h_attrs, [])
      
#      @h_global_params = JSON.parse(@step.method_attrs_json)
#      
#      @h_attrs = JSON.parse(@std_method.attrs_json)
#      ## complement attributes with global parameters - defined at the level of the step                                                                                                    #                       
#      @h_global_params.each_key do |k|
#        @h_attrs[k]={}
#        @h_global_params[k].each_key do |k2|
#          @h_attrs[k][k2] = @h_global_params[k][k2]
#        end
#      end
      puts "Elapsed time 2:" + (Time.now-t).to_s
      
      combinatorial_run_attrs = @h_attrs.keys.select{|k|  @h_attrs[k]['combinatorial_runs'] == true and (h_attr_values[k] and h_attr_values[k].size > 0)}
      # all_against_compl synthesizes group_pairs (not a method attr). Expand one run per
      # [category, complementary] pair before flattening to group_ref / group_comp.
      if all_against_compl && h_attr_values['group_pairs'].is_a?(Array) && h_attr_values['group_pairs'].any?
        combinatorial_run_attrs = (combinatorial_run_attrs + ['group_pairs']).uniq
      end
      
      now = Time.now
      ### call the function for each combinatorial_runs
      h_run = {
        :req_id => @req.id,
        :step_id => @step.id,
        :std_method_id => @std_method.id,
        :project_id => @project.id,
        :command_json => nil,
        :attrs_json => h_attr_values.to_json,
        :user_id => (current_user) ? current_user.id : 1,
        :num => nil,
        :pid => nil,
        :error => nil,
        :status_id => 6,
        :submitted_at => now,
        :created_at => now,
        :async => @h_cmd_params['async']#,
     #   :pred_max_ram => params[:predicted_ram],
     #   :pred_process_duration => params[:predicted_time]
      }
      
      puts "Elapsed time 3:" + (Time.now-t).to_s

      list_of_runs = [[Run.new(h_run), {}]]
      #      applied_combinatorial_run_attrs = []
      combinatorial_run_attrs.each do |attr_name|
        #   logger.debug("ble: " + list_of_runs.to_json)
        list_of_runs = add_runs(list_of_runs, h_attr_values, attr_name) #, applied_combinatorial_run_attrs)
        #        applied_combinatorial_run_attrs.push(attr_name)
      end
      
      puts "Elapsed time 4:" + (Time.now-t).to_s


      ### update params (always set [1] for Basic.set_run h_p[:p], not only when group_pairs is set)
      list_of_runs.each_index do |run_i|
        run = list_of_runs[run_i]
        h_run_attrs = JSON.parse(run[0].attrs_json)
        Basic.flatten_de_group_pairs!(h_run_attrs)
        Basic.normalize_de_group_comp_complementary!(h_run_attrs)
        Basic.resolve_de_empty_groups!(h_run_attrs, de_group_annot_finder) if @step.name == 'de'
        list_of_runs[run_i][0].attrs_json = h_run_attrs.to_json
        list_of_runs[run_i][1] = h_run_attrs
      end
      puts "Elapsed time 5:" + (Time.now-t).to_s

      ### add errors if runs already exists
      # Failed runs (status_id == 4) must not block reruns of the same configuration.
      existing_runs = Run.where(
        :project_id => @project.id,
        :step_id => @step.id,
        :std_method_id => @std_method.id
      ).where.not(status_id: 4).all
      h_existing_runs_by_attrs_json = {}
      existing_runs.each do |r|
        h_existing_runs_by_attrs_json[r.attrs_json] = 1
      end
      list_already_existing_run_i = []
      list_of_runs.each_index do |run_i|
        run = list_of_runs[run_i]
        attrs_json = run[0].attrs_json
        matched = find_duplicate_existing_run(attrs_json, h_existing_runs_by_attrs_json, existing_runs, @step)
        next unless matched

        @h_errors[:already_existing] ||= 0
        @h_errors[:already_existing] += 1
        if matched.status_id.to_i == 3
          @h_errors[:already_existing_success] ||= 0
          @h_errors[:already_existing_success] += 1
        else
          @h_errors[:already_existing_active] ||= 0
          @h_errors[:already_existing_active] += 1
        end
        list_already_existing_run_i.push run_i
      end

      skipped_total = list_already_existing_run_i.size
      requested_total = list_of_runs.size
      if skipped_total.positive?
        @req_duplicate_notice = build_req_skipped_runs_notice(
          requested_total,
          @h_errors[:already_existing_success].to_i,
          @h_errors[:already_existing_active].to_i
        )
      end

      puts "Elapsed time 6:" + (Time.now-t).to_s

      ### delete already existing runs
      list_of_runs2 = list_of_runs.reject.with_index { |e, run_i| list_already_existing_run_i.include? run_i }

      # For single-run steps, ensure we create at most one run and remove existing ones first.
      if !@step.multiple_runs
        if list_of_runs2.size > 1
          logger.warn("[create_runs] single-run step #{@step.name} produced #{list_of_runs2.size} runs; keeping only the first one")
          list_of_runs2 = [list_of_runs2.first]
        end

        existing_step_runs = Run.where(project_id: @project.id, step_id: @step.id).order(created_at: :desc).to_a
        if existing_step_runs.any? { |r| @project.locked_from_publication?(r) }
          raise PublicationLockedDeletionError, 'Cannot replace step runs while a run created before publication still exists.'
        end
        existing_step_runs.each do |existing_run|
          begin
            RunsController.destroy_run_call(@project, existing_run)
          rescue => e
            logger.error("[create_runs] failed to delete existing run #{existing_run.id} for single-run step #{@step.name}: #{e.class} - #{e.message}")
            raise
          end
        end
      end

      if @step.multiple_runs && list_of_runs2.any?
        destroy_failed_runs_replaced_by_new_configs(list_of_runs2)
      end

      ### define num for each run after creation                                                                                                                               
      last_run = Run.where(:project_id => @project.id, :step_id => @step.id).order(:id).last
      i = (last_run) ? (last_run.num+1) : 1

       puts "Elapsed time 7:" + (Time.now-t).to_s
      ### write in files some parameters that take too much space and replace in db by a SHA2
      step_dir = project_dir + @step.name
      Dir.mkdir step_dir if !File.exist? step_dir
      h_sha2= {}
      h_sha2_values={}
      list_of_runs2.each_index do |run_i|
        run = list_of_runs2[run_i][0]
        # output_dir = (@step.multiple_runs == true) ? (step_dir + run.id.to_s) : step_dir
        #        Dir.mkdir output_dir if !File.exist? output_dir
        @h_attrs.each_key do |k|
          if filename = @h_attrs[k]['write_in_file']                                                                                                                                                                                     
            h_run_attrs = JSON.parse(run.attrs_json)
            sha2 = Digest::SHA2.hexdigest h_run_attrs[k]
            
            h_sha2[run_i] ||= {}            
            h_sha2[run_i][k] = sha2
            h_sha2_values[sha2] = h_run_attrs[k]
            h_run_attrs[k] = sha2
            list_of_runs2[run_i][0].attrs_json = h_run_attrs.to_json
          end                                                                                                                                                                                                                            
        end
      end
       puts "Elapsed time 7:" + (Time.now-t).to_s
      ### save runs
      list_of_runs2.each_index do |run_i|
        list_of_runs2[run_i][0].num = i
        list_of_runs2[run_i][0].save
        Basic.save_run list_of_runs2[run_i][0]
        i+=1
      end
       puts "Elapsed time 8:" + (Time.now-t).to_s
      ### write files corresponding to sha2
      list_of_runs2.each_index do |run_i|
        run = list_of_runs2[run_i][0]
        output_dir = (@step.multiple_runs == true) ? (step_dir + run.id.to_s) : step_dir
        Dir.mkdir output_dir if !File.exist? output_dir
        if h_sha2[run_i]
          h_sha2[run_i].each_key do |k|
            sha2 = h_sha2[run_i][k]
            filename = @h_attrs[k]['write_in_file']
            filepath = output_dir + filename                                                             
            File.open(filepath, 'w') do |f|                                                                                                                                  
              f.write(h_sha2_values[sha2])                                                                        
            end           
          end
        end
      end

      # Build metadata-based cell universe (filtered_in/out.bin) then move staged binaries into the run dir.
      if @step.name.to_s == 'de'
        list_of_runs2.each_index do |run_i|
          h_run_attrs = Basic.safe_parse_json(list_of_runs2[run_i][0].attrs_json, {})
          Basic.apply_de_metadata_cell_universe_attrs!(
            project: @project,
            project_dir: project_dir,
            h_run_attrs: h_run_attrs,
            logger: logger
          )
          list_of_runs2[run_i][0].attrs_json = h_run_attrs.to_json
          list_of_runs2[run_i][0].save!
          list_of_runs2[run_i][1] = h_run_attrs if list_of_runs2[run_i][1].is_a?(Hash)
        end
        attach_de_cell_universe_files!(list_of_runs2, project_dir, step_dir)
      end

      list_of_h_p = []

      puts "Elapsed time 9:" + (Time.now-t).to_s
      h_annots ={}
      Annot.where(:project_id => @project.id).all.map{|a| h_annots[a.id] = a}
      ### need to have the run_id to determine the output_dir and build the command
      list_of_runs2.each_index do |run_i|
        run = list_of_runs2[run_i][0]
        h_p = {
          :project => @project,
          :h_cmd_params => @h_cmd_params.dup,
          :run => run,
          :p => list_of_runs2[run_i][1],
          :h_attrs => @h_attrs,
          :step => @step,
          :h_data_classes => @h_data_classes,
          :std_method => @std_method,
          :h_env => @h_env,
          :h_annots => h_annots,
          :el_time => t,
          :user_id => (current_user) ? current_user.id : 1
        }
        list_of_h_p.push h_p
        logger.debug("BLOUUUUU:" + h_p.to_json)
        #h_res = Basic.set_run(logger, h_p)
      end
      Basic.upd_project_step @project, @step.id
      @project.broadcast @step.id
#      @req.delay.set_runs(list_of_runs2, list_of_h_p)
      @req.set_runs(list_of_runs2, list_of_h_p)

#      Basic.upd_project_step @project, @step.id


#      puts "Elapsed time 10:" + (Time.now-t).to_s
#      list_of_runs2.each_index do |run_i|
#        run = list_of_runs2[run_i][0]
#        if !h_res[:error]
#          #  ### init active_run -- OBSOLETE as active_run is created at the same time as run
#          #   h_res = Basic.init_active_run(run)
#          
#          if !h_res[:error] and run.async == false
#            logger.debug("START RUN #{run.id} SYNCHRONEOUSLY")
#            ## execute run
#            Basic.exec_run(run)
#          end
#        end
#      end
##      
 #     puts "Elapsed time 11:" + (Time.now-t).to_s
 #     ActiveRecord::Base.transaction do
 #       list_of_runs2.each_index do |run_i|
 #         run = list_of_runs2[run_i][0]
 #         
 #         ### update run status
 #         if h_res[:error]
 #           h_to_upd = {:status_id => 4}
 #           Basic.upd_run(@project, run, h_to_upd, true)
 #         end
 #       end
 #       
 #     end

    end
  end

  # POST /reqs
  # POST /reqs.json
  def create

    if @project.older_than_latest_active_version?
      msg = helpers.legacy_version_new_analysis_message
      respond_to do |format|
        format.html { redirect_to project_path(@project, view: 'analysis'), alert: msg }
        format.json { render json: { status: 'failed', errors: msg }, status: :unprocessable_entity }
      end
      return
    end

    project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')) + @project.user.id.to_s + @project.key  
    
    @req = Req.new(req_params)
    @req.project_id = @project.id
    
    @h_env = JSON.parse(@project.version.env_json)
    logger.debug("H_ENV: " + @h_env.to_json)
    @std_method = @req.std_method
    @step = @req.step
 
    @h_attrs = {}
    @h_errors = {}
    
    if @std_method and @step

     # ## cell_filtering
     # 
     # if @step.id == 9
     #   ## write list of filtered cells
     #   filepath = project_dir + 'filtered_out_cells.txt'
     #   File.open(filepath, 'w') do |f|
     #     f.write(params[:req][:all_filtered])
     #   end
     # end

      h_global_params = JSON.parse(@step.method_attrs_json)
      
      @h_attrs = JSON.parse(@std_method.attrs_json)
      ## complement attributes with global parameters - defined at the level of the step                              
      
      h_global_params.each_key do |k|
        @h_attrs[k]={}
        h_global_params[k].each_key do |k2|
          @h_attrs[k][k2] = h_global_params[k][k2]
        end
      end

      Basic.ensure_de_cell_universe_attrs_and_layout!(@step, @h_attrs, [])

      #      ### apply write_in_file
      #      @h_attrs.each_key do |k|
      #        if filename = @h_attrs[k]['write_in_file']
      #          filepath = project_dir + filename
      #          File.open(filepath, 'w') do |f|
      #             f.write(params[:attrs][k])
      #          end
      #        end
      #      end
    end
    
    tmp_attrs = params[:attrs]

    if tmp_attrs
      tmp_attrs.each_pair do |k, v|
        if @h_attrs[k] and @h_attrs[k]['req_data_structure'] and ["array", "hash"].include? @h_attrs[k]['req_data_structure']
          # Only parse as JSON if the value looks like JSON (starts with '{' or '[')
          # Otherwise, keep it as a string
          if v.is_a?(String) && (v.strip.start_with?('{') || v.strip.start_with?('['))
            tmp_attrs[k] = Basic.safe_parse_json(v, nil)
          else
            # If it's not JSON but expected to be array/hash, keep as string
            # This handles cases where the value is a simple string path
            tmp_attrs[k] = v
          end
        end
      end
    end

    # Enforce deterministic input_matrix payload for cell_filtering.
    # This prevents unexpected /attrs/* datasets from being used as matrix input.
    if @step&.name == 'cell_filtering'
      asap_docker_image = Basic.get_asap_docker(@project.version)
      parsing_step = Step.where(name: 'parsing', docker_image_id: asap_docker_image&.id).first
      parsing_runs = parsing_step ? Run.where(project_id: @project.id, step_id: parsing_step.id).order(created_at: :desc) : Run.none
      parsing_run = parsing_runs.where(status_id: 3).first || parsing_runs.first

      selected_dataset = tmp_attrs && (tmp_attrs['input_matrix_dataset'] || tmp_attrs[:input_matrix_dataset])
      selected_dataset = selected_dataset.to_s
      selected_dataset = '/matrix' unless selected_dataset == '/matrix' || selected_dataset.start_with?('/layers/')

      if parsing_run
        # filter.v8.py reads the parsing loom as is (DE tables and other 2D /attrs included), so there is no
        # stripped copy any more (parsing/output_cell_filtering_input.loom, which also lost the spatial images).
        tmp_attrs ||= {}
        tmp_attrs['input_matrix'] = [{
          'run_id' => parsing_run.id,
          'output_attr_name' => 'output_matrix',
          'output_filename' => 'parsing/output.loom',
          'output_dataset' => selected_dataset
        }]
      end

      tmp_attrs.delete('input_matrix_dataset') if tmp_attrs
      tmp_attrs.delete(:input_matrix_dataset) if tmp_attrs
    end

    if @step&.name == 'module_score' && tmp_attrs
      source = tmp_attrs['geneset_source'] || tmp_attrs[:geneset_source]
      if source.to_s == 'global'
        tmp_attrs.delete('geneset')
        tmp_attrs.delete(:geneset)
        tmp_attrs.delete('geneset_sel')
        tmp_attrs.delete(:geneset_sel)
      elsif source.to_s == 'loom'
        tmp_attrs.delete('global_gene_set_collection_id')
        tmp_attrs.delete(:global_gene_set_collection_id)
        tmp_attrs.delete('global_gene_set_item_id')
        tmp_attrs.delete(:global_gene_set_item_id)
      end
    end

    if @step&.name == 'ge' && tmp_attrs
      de_filter = Basic.safe_parse_json(@project.de_filter_json, { 'fc_cutoff' => 2, 'fdr_cutoff' => 0.05 })
      if constraint_value_blank?(fetch_attr_value(tmp_attrs, 'fdr_cutoff'))
        tmp_attrs['fdr_cutoff'] = de_filter['fdr_cutoff'].to_s
      end
      if constraint_value_blank?(fetch_attr_value(tmp_attrs, 'fc_cutoff'))
        tmp_attrs['fc_cutoff'] = de_filter['fc_cutoff'].to_s
      end
    end

    constraint_errors = validate_required_if_constraints(@h_attrs, tmp_attrs || {})
    if @step&.name == 'module_score'
      constraint_errors.concat(validate_module_score_gene_set_constraints(tmp_attrs || {}))
    end
    if @step&.name == 'ge'
      constraint_errors.concat(validate_ge_gene_set_constraints(tmp_attrs || {}))
    end
    if @step&.name == 'de' && tmp_attrs
      # Empty/too-small DE groups fail in de.v8.py after queueing; catch them here, and turn an empty
      # "Not selected" category of a saved selection into the complementary (vs all other cells) mode.
      constraint_errors.concat(Basic.resolve_de_empty_groups!(tmp_attrs, de_group_annot_finder))
    end
    if constraint_errors.any?
      respond_to do |format|
        format.json { render json: { status: 'failed', errors: constraint_errors.join('; ') }, status: :unprocessable_entity }
      end
      return
    end

    @req.attrs_json = (tmp_attrs) ? tmp_attrs.to_json : "{}"
    @req.user_id = (current_user) ? current_user.id : 1

    

    respond_to do |format|
      if @req.save

        create_runs()
        return if performed? # refused by create_runs (method not available for this input), response already sent
        errors_txt = @req_duplicate_notice.presence
        if errors_txt.blank? && @h_errors[:already_existing].to_i.positive?
          n = @h_errors[:already_existing]
          errors_txt = "#{n} configuration#{(n > 1) ? 's' : ''} #{(n > 1) ? 'were' : 'was'} already launched, #{(n > 1) ? 'they were' : 'it was'} not added."
        end

        format.json do
          render json: {
            status: 'success',
            errors: errors_txt,
            notice: @req_duplicate_notice
          }
        end
 #       format.html { redirect_to @req, notice: 'Req was successfully created.' }
 #       format.json { render :show, status: :created, location: @req }
      else
        format.json { render :json => {:status => 'failed', :log =>  tmp_attrs.to_json}}
 #       format.html { render :new }
 #       format.json { render json: @req.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /reqs/1
  # PATCH/PUT /reqs/1.json
  def update
    respond_to do |format|
      if @req.update(req_params)
        format.json { render json: { status: 'success' } }
      else
        format.json { render json: { status: 'failed', errors: @req.errors.full_messages }, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /reqs/1
  # DELETE /reqs/1.json
  def destroy
    @project = @req.project
    if owner_or_admin_obj? @req, @project #or (current_user.id and @req.user_id == current_user.id) or (@project.sandbox == true and @project.key == session[:project_key])
      @req.runs.each do |r|
        next if @project.locked_from_publication?(r)

        RunsController.destroy_run_call(@req.project, r)
      end
      Run.where(req_id: @req.id).update_all(req_id: nil)
      @req.destroy
      respond_to do |format|
        format.html { redirect_to reqs_url, notice: 'Req was successfully destroyed.' }
        format.json { head :no_content }
      end
    end
  end

  private

    def de_group_annot_finder
      project_id = @project.id
      ->(annot_id) { Annot.find_by(id: annot_id, project_id: project_id) }
    end

    def find_duplicate_existing_run(attrs_json, h_existing_hashes, existing_runs, step)
      if h_existing_hashes[attrs_json]
        return existing_runs.find { |r| r.attrs_json == attrs_json }
      end
      return nil unless step&.name == 'normalization' && existing_runs.any?

      fp_new = normalization_run_fingerprint(attrs_json)
      return nil if fp_new[:run_id].to_i <= 0

      existing_runs.find { |r| normalization_run_fingerprint(r.attrs_json) == fp_new }
    end

    def build_req_skipped_runs_notice(requested, success_count, active_count)
      skipped = success_count + active_count
      return nil if skipped <= 0

      if success_count.positive? && active_count.positive?
        "#{skipped} of #{requested} requested runs were not created: #{success_count} because the same configuration already finished successfully; #{active_count} because the same configuration is already running or queued."
      elsif success_count.positive?
        "#{skipped} of #{requested} requested runs were not created because the same configuration already finished successfully."
      else
        "#{skipped} of #{requested} requested runs were not created because the same configuration is already running or queued."
      end
    end

    def destroy_failed_runs_replaced_by_new_configs(list_of_runs2)
      failed = Run.where(
        project_id: @project.id,
        step_id: @step.id,
        std_method_id: @std_method.id,
        status_id: 4
      ).to_a
      return if failed.empty?

      doomed = []
      list_of_runs2.each do |tuple|
        attrs_json = tuple[0].attrs_json
        failed.each do |fr|
          doomed << fr if attrs_json_equivalent_for_req_dedupe?(fr.attrs_json, attrs_json, @step)
        end
      end
      doomed.uniq.each do |run|
        next if @project.locked_from_publication?(run)

        RunsController.destroy_run_call(@project, run)
      end
    end

    def attrs_json_equivalent_for_req_dedupe?(a_json, b_json, step)
      return true if a_json == b_json
      return false unless step&.name == 'normalization'

      normalization_run_fingerprint(a_json) == normalization_run_fingerprint(b_json)
    end

    def normalization_run_fingerprint(attrs_json)
      h = Basic.safe_parse_json(attrs_json, {})
      im = h['input_matrix'] || h[:input_matrix]
      im = im.first if im.is_a?(Array)
      im = im || {}
      {
        run_id: (im['run_id'] || im[:run_id]).to_i,
        annot_id: (im['annot_id'] || im[:annot_id]).to_i,
        scale_factor: h['scale_factor'].to_s
      }
    end

    def validate_required_if_constraints(h_attrs, h_attr_values)
      errors = []
      return errors unless h_attrs.is_a?(Hash)

      h_attrs.each_pair do |attr_name, attr_config|
        next unless attr_config.is_a?(Hash)

        constraints = attr_config['constraints']
        next unless constraints.is_a?(Hash)

        entries = normalize_required_if_entries(constraints['required_if'])
        next if entries.empty?

        is_required = entries.all? { |entry| required_if_entry_satisfied?(h_attr_values, entry) }
        next unless is_required

        value = fetch_attr_value(h_attr_values, attr_name)
        next unless constraint_value_blank?(value)

        label = attr_config['label'].presence || attr_name.to_s.humanize
        errors << "#{label}: This field is required"
      end

      errors
    end

    def validate_ge_gene_set_constraints(h_attr_values)
      errors = []
      gene_set_id = fetch_attr_value(h_attr_values, 'gene_set_id')
      errors << 'Gene set collection: This field is required' if constraint_value_blank?(gene_set_id)
      errors
    end

    def validate_module_score_gene_set_constraints(h_attr_values)
      errors = []
      source = fetch_attr_value(h_attr_values, 'geneset_source').to_s.strip
      if source.blank?
        errors << 'Gene set source: This field is required'
        return errors
      end

      case source
      when 'global'
        collection = fetch_attr_value(h_attr_values, 'global_gene_set_collection_id')
        item = fetch_attr_value(h_attr_values, 'global_gene_set_item_id')
        errors << 'Gene set collection: This field is required' if constraint_value_blank?(collection)
        errors << 'Gene set: This field is required' if constraint_value_blank?(item)
      when 'loom'
        geneset = fetch_attr_value(h_attr_values, 'geneset')
        sel = fetch_attr_value(h_attr_values, 'geneset_sel')
        errors << 'Gene set metadata: This field is required' if constraint_value_blank?(geneset)
        errors << 'Gene set category: This field is required' if constraint_value_blank?(sel)
      else
        errors << 'Gene set source: Invalid value'
      end

      errors
    end

    def normalize_required_if_entries(required_if)
      return [] if required_if.blank?

      if required_if.is_a?(Array)
        return required_if.filter_map do |entry|
          next unless entry.is_a?(Hash)
          attr = entry['attr'] || entry[:attr]
          next if attr.blank?

          equals = if entry.key?('equals')
                     entry['equals']
                   else
                     entry[:equals]
                   end
          min = entry.key?('min') ? entry['min'] : entry[:min]
          { attr: attr.to_s, equals: equals, min: min }
        end
      end

      if required_if.is_a?(Hash)
        return required_if.map { |attr, expected| { attr: attr.to_s, equals: expected } }
      end

      []
    end

    def fetch_attr_value(h_attr_values, key)
      return nil unless h_attr_values
      h_attr_values[key.to_s] || h_attr_values[key.to_sym]
    end

    # { attr:, equals: } compares values; { attr:, min: } holds when the value is a number >= min. attr may be a
    # path into an input_data selection ("input_matrix.nber_cols"), as in form_req_controller.js.
    def required_if_entry_satisfied?(h_attr_values, entry)
      actual = constraint_attr_value(h_attr_values, entry[:attr])
      return values_equal_for_constraint?(actual, entry[:equals]) if entry[:min].nil?

      number = Float(actual.to_s, exception: false)
      !number.nil? && number >= entry[:min].to_f
    end

    def constraint_attr_value(h_attr_values, path)
      parts = path.to_s.split('.').map(&:strip).reject(&:blank?)
      return nil if parts.empty?

      value = fetch_attr_value(h_attr_values, parts.first)
      value = Basic.safe_parse_json(value, value) if value.is_a?(String) && value.start_with?('{', '[')
      parts.drop(1).each do |part|
        value = value.first if value.is_a?(Array)
        return nil unless value.is_a?(Hash)

        value = value[part] || value[part.to_sym]
      end
      # The selection may lack the cell count: read it from the selected matrix, as the large-dataset gate does
      if value.nil? && parts == %w[input_matrix nber_cols]
        cols = Basic.input_matrix_nber_cols_from_attrs_or_payload(h_attr_values)
        value = cols if cols.positive?
      end
      value
    end

    def normalize_boolean_like(value)
      return value if value == true || value == false

      if value.is_a?(String)
        v = value.strip.downcase
        return true if %w[true 1].include?(v)
        return false if %w[false 0].include?(v)
      end

      value
    end

    def values_equal_for_constraint?(actual, expected)
      normalize_boolean_like(actual).to_s == normalize_boolean_like(expected).to_s
    end

    def constraint_value_blank?(value)
      return true if value.nil?
      return value.empty? if value.is_a?(Array) || value.is_a?(Hash)
      return value.strip.empty? if value.is_a?(String)

      false
    end

    # Use callbacks to share common setup or constraints between actions.
    def set_project
      @project = Project.find_by_key(params[:project_key])
    end
  
    def set_req
      @req = Req.find(params[:id])
    end

    # Launching analyses requires analyze rights on the target project
    # (owner, admin, guest's own sandbox, or a share with analyze_perm).
    def authorize_req_project_analyze_access
      return if @project && analyzable?(@project)

      respond_to do |format|
        format.html { render 'shared/unauthorized', status: :forbidden }
        format.json { render json: { status: 'failed', errors: 'Not authorized' }, status: :forbidden }
        format.any { render plain: 'Not authorized', status: :forbidden }
      end
    end

    # Never trust parameters from the scary internet, only allow the white list through.
    def req_params
      params.fetch(:req).permit(:step_id, :std_method_id) 
    end

    def de_input_matrix_nber_cols_from_attrs(h_attr_values)
      Basic.input_matrix_nber_cols_from_attrs(h_attr_values)
    end

    # Move staged filtered_in.bin / filtered_out.bin from tmp into the DE run dir and
    # rewrite attrs to the project-relative run path.
    def attach_de_cell_universe_files!(list_of_runs2, project_dir, step_dir)
      list_of_runs2.each_index do |run_i|
        run = list_of_runs2[run_i][0]
        h_run_attrs = Basic.safe_parse_json(run.attrs_json, {})
        staged_rel = h_run_attrs['cell_universe_file'].to_s
        next if staged_rel.blank?

        mode = h_run_attrs['cell_universe_mode'].to_s.strip.downcase == 'out' ? 'out' : 'in'
        staged_abs = project_dir + staged_rel
        unless File.file?(staged_abs)
          raise "DE cell universe file not found: #{staged_rel}"
        end

        output_dir = (@step.multiple_runs == true) ? (step_dir + run.id.to_s) : step_dir
        FileUtils.mkdir_p(output_dir)
        dest_name = mode == 'out' ? 'filtered_out.bin' : 'filtered_in.bin'
        dest_abs = output_dir + dest_name
        FileUtils.mv(staged_abs.to_s, dest_abs.to_s)

        run_rel = if @step.multiple_runs == true
                    File.join(@step.name, run.id.to_s, dest_name)
                  else
                    File.join(@step.name, dest_name)
                  end
        h_run_attrs['cell_universe_file'] = run_rel
        h_run_attrs['cell_universe_mode'] = mode
        list_of_runs2[run_i][0].attrs_json = h_run_attrs.to_json
        list_of_runs2[run_i][0].save!
        list_of_runs2[run_i][1] = h_run_attrs if list_of_runs2[run_i][1].is_a?(Hash)
      end
    end

end
