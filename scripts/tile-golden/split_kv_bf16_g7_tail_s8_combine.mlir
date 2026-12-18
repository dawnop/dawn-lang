cuda_tile.module @m {
  entry @split_kv_bf16_g7_tail_s8_combine(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1, %2, %3 = get_tile_block_id : tile<i32>
    %4 = constant <i32: 8> : tile<i32>
    %5 = muli %3, %4 : tile<i32>
    %6 = constant <f32: -Infinity> : tile<16x1xf32>
    %7 = constant <i32: 0> : tile<i32>
    %8 = constant <i32: 8> : tile<i32>
    %9 = constant <i32: 1> : tile<i32>
    %10 = for %11 in (%7 to %8, step %9) : tile<i32> iter_values(%12 = %6) -> (tile<16x1xf32>) {
      %13 = addi %5, %11 : tile<i32>
      %14 = assume div_by<16>, %arg1 : tile<ptr<f32>>
      %15 = make_tensor_view %14, shape = [16, 7, 1], strides = [7, 1, 1] : tensor_view<16x7x1xf32, strides=[7, 1, 1]>
      %16 = make_partition_view %15 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>
      %17, %18, %19 = get_tile_block_id : tile<i32>
      %20, %21, %22 = get_tile_block_id : tile<i32>
      %23, %24 = load_view_tko weak %16[%13, %17, %21] token=%0 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x1xf32>, token
      %25 = reshape %23 : tile<1x16x1xf32> -> tile<16x1xf32>
      %26 = maxf %12, %25 : tile<16x1xf32>
      continue %26 : tile<16x1xf32>
    }
    %27 = constant <f32: 0.0> : tile<16x1xf32>
    %28 = constant <f32: 0.0> : tile<16x128xf32>
    %29 = constant <i32: 0> : tile<i32>
    %30 = constant <i32: 8> : tile<i32>
    %31 = constant <i32: 1> : tile<i32>
    %32, %33 = for %34 in (%29 to %30, step %31) : tile<i32> iter_values(%35 = %27, %36 = %28) -> (tile<16x1xf32>, tile<16x128xf32>) {
      %37 = addi %5, %34 : tile<i32>
      %38 = assume div_by<16>, %arg1 : tile<ptr<f32>>
      %39 = make_tensor_view %38, shape = [16, 7, 1], strides = [7, 1, 1] : tensor_view<16x7x1xf32, strides=[7, 1, 1]>
      %40 = make_partition_view %39 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>
      %41, %42, %43 = get_tile_block_id : tile<i32>
      %44, %45, %46 = get_tile_block_id : tile<i32>
      %47, %48 = load_view_tko weak %40[%37, %41, %45] token=%0 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x1xf32>, token
      %49 = reshape %47 : tile<1x16x1xf32> -> tile<16x1xf32>
      %50 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %51 = make_tensor_view %50, shape = [16, 7, 128], strides = [896, 128, 1] : tensor_view<16x7x128xf32, strides=[896, 128, 1]>
      %52 = make_partition_view %51 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<16x7x128xf32, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>
      %53, %54 = load_view_tko weak %52[%37, %41, %45] token=%0 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<16x7x128xf32, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x128xf32>, token
      %55 = reshape %53 : tile<1x16x128xf32> -> tile<16x128xf32>
      %56 = subf %49, %10 rounding<nearest_even> : tile<16x1xf32>
      %57 = exp2 %56 flush_to_zero : tile<16x1xf32>
      %58 = addf %35, %57 rounding<nearest_even> : tile<16x1xf32>
      %59 = broadcast %57 : tile<16x1xf32> -> tile<16x128xf32>
      %60 = mulf %55, %59 rounding<nearest_even> : tile<16x128xf32>
      %61 = addf %36, %60 rounding<nearest_even> : tile<16x128xf32>
      continue %58, %61 : tile<16x1xf32>, tile<16x128xf32>
    }
    %62 = broadcast %32 : tile<16x1xf32> -> tile<16x128xf32>
    %63 = divf %33, %62 rounding<approx> flush_to_zero : tile<16x128xf32>
    %64 = ftof %63 rounding<nearest_even> : tile<16x128xf32> -> tile<16x128xbf16>
    %65 = reshape %64 : tile<16x128xbf16> -> tile<1x16x128xbf16>
    %66 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %67 = make_tensor_view %66, shape = [2, 7, 128], strides = [896, 128, 1] : tensor_view<2x7x128xbf16, strides=[896, 128, 1]>
    %68 = make_partition_view %67 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<2x7x128xbf16, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>
    %69, %70, %71 = get_tile_block_id : tile<i32>
    %72, %73, %74 = get_tile_block_id : tile<i32>
    %75, %76, %77 = get_tile_block_id : tile<i32>
    %78 = store_view_tko weak %65, %68[%71, %72, %76] token=%0 : tile<1x16x128xbf16>, partition_view<tile=(1x16x128), padding_value = zero, tensor_view<2x7x128xbf16, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
